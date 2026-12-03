# Rebuilding a CFS-C kernel image with files added to its initramfs

How `payload/kimage.py` adds files to the initramfs of the kernel that Creality ships for the
X2000E K1 family on the CFS-C line (V1.1.0.27). The installer runs it on the printer. On a
computer it works the same way, with Python's `lzma` module (`python3 payload/kimage.py ...`;
no other files needed). Everything here was checked on the 20260428 and 20260703 kernels, and
the results were booted in the scribbler emulator with the factory SPL and with nocryboot 0.6.

```
kimage.py info KERNEL                      # layout, sizes, SHA-256, and our marker if present
kimage.py extract KERNEL bin/seed.sh OUT   # one file from the initramfs
kimage.py build KERNEL OUT --dir k1fix --file linuxrc=SRC:755 --file k1fix/x.sh=SRC:644 ...
          [--xz PATH] [--tmp DIR]          # PATH: an xz program, when Python has no lzma
```

## The layers

| Layer | Where | What |
|---|---|---|
| uImage | partition `kernel` (p5) or `kernel2` (p6), offset 0 | 64-byte header: magic `27051956`, header CRC32 (computed with the CRC field zeroed), data size, load = entry = `0x80f00000`, data CRC32, os 5 (Linux), arch 5 (MIPS), type 2 (kernel), comp 0 (none), name `Linux-5.10.186`. Size 0x720000 data + 64 = 7471168 bytes in both builds. |
| xImage | uImage data | Ingenic's self-unpacking loader, then gzip data at data offset `0x4230` (file offset `0x4270`), then zero padding to the end. |
| gzip | xImage + 0x4230 | `1f 8b 08 08`, mtime, `02 03`, FNAME `vmlinux.bin`, raw deflate, CRC32, ISIZE. Length 7450213 (20260703) / 7450268 (20260428). |
| vmlinux | gunzipped | 13536864 bytes. The DTB and the command line (`rdinit=/linuxrc ...`, from the DTB) are built in. |
| initramfs | vmlinux offset `0xa9885c` | XZ stream: check CRC32, LZMA2. Length 2387600 (20260703) / 2387660 (20260428). `__initramfs_size` (u32 LE) sits at the next 8-byte boundary after the stream: `0xcdf6f0` / `0xcdf728`. Then the rest of the kernel. |
| cpio | unxz'd | newc, 8474624 bytes, 934 entries, ends `TRAILER!!!`, padded with zeros. `/linuxrc` is a link to busybox; `/bin/seed.sh` mounts the partitions and starts Creality's services. |

## How the loader finds the gzip data

The xImage loader calls its gunzip with two register pairs, both near its start (data offset
0x34..0x40 in both builds):

```
lui   a0, 0x80f0 ; addiu a0, a0, 0x4230     # start of the gzip data (virtual address)
lui   a1, 0x0071 ; ori   a1, a1, 0xae65     # its length, exactly (7450213)
```

`kimage.py` looks for that pattern (`3c04xxxx 2484xxxx 3c05xxxx 34a5xxxx`) in the first 1 KiB.
offset = start - load address. The loader is not changed: **the new gzip data must have exactly
the old length.** Python's zlib at level 9 comes out about 20 KB shorter. The difference is made
up by lengthening the gzip header's FNAME field (`vmlinux.bin` followed by spaces). The loader's
gunzip skips FNAME (it tests flag bit 3), as the kernel's own gunzip does. FEXTRA and FCOMMENT
are not used. If the new data were longer, `kimage.py` refuses.

## How the initramfs is found and replaced

1. Find each `fd 37 7a 58 5a 00` whose stream-flags CRC32 is right. For each one, the stream end
   is a `YZ` footer with a valid CRC32 whose stream length (end - start) equals the u32 LE at the
   next 8-byte boundary after the end. After a rebuild there are zeros between the shorter stream
   and that word, and these are skipped. Exactly one candidate must match.
2. The new initramfs is **the original cpio byte for byte, then a second newc cpio** with the
   added files and its own `TRAILER!!!`, padded to 512. The kernel unpacks both. A regular file
   replaces an existing entry of the same name, even a link (`clean_path` unlinks an entry of
   another type; same type: `O_TRUNC`). The 20260703 build gets `/linuxrc` (the boot hook,
   replacing the busybox link), `/bin/seed.sh` (with one line added) and `/k1fix/*`.
3. XZ options **the kernel's decompressor accepts**:
   - check CRC32 (`--check=crc32`): the in-kernel xz decoder rejects CRC64/SHA-256;
   - LZMA2 only: there is no MIPS BCJ filter in the kernel's xz decoder, so no filter chain;
   - any dictionary size: the initramfs is decoded with `XZ_DYNALLOC`.
   `xz --format=xz --check=crc32 --lzma2=preset=6,lc=0,lp=2,pb=2,dict=4MiB -T1`: lp=2/pb=2 suit
   4-byte MIPS instructions, and this needs 48 MiB to compress. Sizes for the 20260703 cpio:
   Creality's stream 2387600; this setting 2368668 for the cpio alone, 2374776 with our 25 KB of
   additions. That leaves about 12.8 KB of room. With an 8 MiB dictionary it is 2367852 (19.7 KB
   of room), but that needs 94 MiB, and the running printer has about 125 MiB free.
   `xz -9` without the lc/lp/pb change gains only 420 bytes.
4. The new stream goes at the same offset, the rest of the old room is zeroed, and
   `__initramfs_size` is set to the new length. **The new stream must not be longer than the old
   one**: nothing after it can move. `unpack_to_rootfs` skips zero bytes between archives, so
   zero padding is harmless either way.

## Checks after building (all in `kimage.py build`, which refuses on any difference)

- the uImage header CRC and data CRC are recomputed, and the header is otherwise unchanged
  (name, load address, time);
- the payload length is the same; the loader and the padding after the gzip data are unchanged;
- the image is opened again from the file: gunzip with CRC32 and ISIZE checked, the initramfs
  found by the same search, unxz'd, its cpio equal (length and SHA-256) to the one built;
- vmlinux equal to the original everywhere outside the initramfs room and `__initramfs_size`.

`install.sh` also re-runs `info` and `extract` on the result and checks that the marker
(`/k1fix/VERSION`) and seed.sh are there, before it writes anything.

## What the boot loader checks

- **Creality's SPL** (the 1.3.3.5 package's, kept by the CFS-C update) reads `ota` (p1).
  `ota:kernel2` selects slot B (rtos2/kernel2/rootfs2), anything else slot A. It loads the slot's
  rtos image and then the uImage at 0x80f00000 and jumps to it. Its own command line is ignored
  (`CONFIG_MIPS_CMDLINE_FROM_DTB`). In the emulator it booted the rebuilt image; whether it
  verifies the data CRC was not established, and the CRC is correct anyway.
- **nocryboot** (0.6, K1) checks that a slot is complete before it starts it: the uImage header
  (Linux type, plausible load address and size), a valid rtos header, a squashfs signature. It
  does not checksum anything. It counts starts when `nocryboot:try=<A|B>:left=<n>` is in the
  second sector of `ota`, and goes back to the other slot when the count runs out. SEEN in
  scribbler: it boots the CFS-C 5.10 kernel, both stock and rebuilt.
- A kernel that panics reboots by itself after 10 s (`CONFIG_PANIC_TIMEOUT=10`). Under nocryboot
  the count therefore runs out without anyone touching the printer. Under Creality's SPL the
  printer would boot-loop.

## Ideas for scribbler's host-side version

`kimage.py` is standalone (Python 3.8+, stdlib only). On a computer, `build` with Python's
`lzma` gives byte-identical output to the `--xz` path with XZ Utils 5.8. A host tool can call
`kimage.build`'s steps directly, or run the script with `--file` arguments per added file.
