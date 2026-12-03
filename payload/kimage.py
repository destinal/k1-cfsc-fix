#!/usr/bin/env python3
# kimage.py: read and rebuild the kernel image of Creality's X2000E printers on the CFS-C
# firmware line (K1 family, V1.1.0.27): uImage -> Ingenic xImage -> gzip vmlinux -> XZ initramfs.
# SPDX-License-Identifier: GPL-2.0-only
#
# Runs on the printer (its Python 3.8, which has zlib but no lzma: XZ goes through an `xz`
# program, --xz PATH) and on a computer (Python 3 with lzma, or an `xz` program).
#
#   kimage.py info KERNEL                       what the image is; exit 0 if it can be rebuilt
#   kimage.py extract KERNEL PATH OUT           one file of the initramfs (e.g. bin/seed.sh)
#   kimage.py build KERNEL OUT --file DEST=SRC[:MODE] ... [--dir DEST[:MODE]] ...
#                                               the same image with these files added to its
#                                               initramfs (a later entry replaces an earlier one)
#   common options: --xz PATH (the xz program; default: Python's lzma, else `xz` on PATH),
#                   --tmp DIR (where big temporary files go; default: the output's folder)
#
# The recipe (docs/kernel-repack.md):
#   1. uImage: 64-byte header (magic 27051956, header CRC, data CRC), type kernel, no
#      compression. Its payload is the xImage.
#   2. xImage: a self-unpacking loader that calls its gunzip with `lui a0/addiu a0` = start of
#      the gzip data and `lui a1/ori a1` = its exact length. The new gzip data must have exactly
#      that length: it is padded with the gzip header's file name field (FNAME), which the
#      loader skips. Nothing in the loader is changed.
#   3. vmlinux: the initramfs is the XZ stream whose length is stored right after it, at the
#      next 8-byte boundary (__initramfs_size). The new XZ stream is written at the same place;
#      it must not be longer. __initramfs_size is set to its length, the rest is zeroed.
#   4. initramfs: the original newc cpio, byte for byte, followed by a second newc cpio with the
#      added files. The kernel unpacks both; an added file replaces the one of the same name.
#   5. XZ options the kernel's decompressor takes: check CRC32 (not CRC64), LZMA2 only (no BCJ
#      filter for MIPS exists in it); lc=0 lp=2 pb=2 (32-bit MIPS code) with a 4 MiB dictionary
#      make it about 19 KB smaller than Creality's (xz -6), which leaves room for the additions,
#      and needs 48 MiB to compress (the printer has about 120 MiB free while running).
import os, struct, subprocess, sys, zlib, hashlib, shutil

try:
    import lzma
except ImportError:
    lzma = None

UIMAGE_MAGIC = 0x27051956
XZ_MAGIC = b'\xfd7zXZ\x00'
XZ_OPTS = ['--format=xz', '--check=crc32', '--lzma2=preset=6,lc=0,lp=2,pb=2,dict=4MiB', '-T1']


class Fail(Exception):
    pass


def u32be(b, o):
    return struct.unpack_from('>I', b, o)[0]


def u32le(b, o):
    return struct.unpack_from('<I', b, o)[0]


# ---- uImage --------------------------------------------------------------------------------
def parse_uimage(d):
    if len(d) < 64 or u32be(d, 0) != UIMAGE_MAGIC:
        raise Fail('not a uImage')
    hdr = bytearray(d[:64])
    hcrc = u32be(hdr, 4)
    hdr[4:8] = b'\0\0\0\0'
    if zlib.crc32(bytes(hdr)) & 0xffffffff != hcrc:
        raise Fail('uImage header CRC is wrong')
    size, load, ep, dcrc = struct.unpack_from('>IIII', d, 12)
    os_, arch, typ, comp = d[28], d[29], d[30], d[31]
    name = d[32:64].split(b'\0')[0].decode('latin-1')
    if len(d) < 64 + size:
        raise Fail('uImage is cut short')
    payload = d[64:64 + size]
    if zlib.crc32(payload) & 0xffffffff != dcrc:
        raise Fail('uImage data CRC is wrong')
    if (os_, arch, typ, comp) != (5, 5, 2, 0):
        raise Fail('not an uncompressed MIPS Linux kernel uImage (os %d arch %d type %d comp %d)' % (os_, arch, typ, comp))
    return dict(size=size, load=load, ep=ep, name=name, payload=payload, header=bytes(d[:64]))


def make_uimage(old_header, payload):
    h = bytearray(old_header)
    struct.pack_into('>I', h, 12, len(payload))
    struct.pack_into('>I', h, 24, zlib.crc32(payload) & 0xffffffff)
    h[4:8] = b'\0\0\0\0'
    struct.pack_into('>I', h, 4, zlib.crc32(bytes(h)) & 0xffffffff)
    return bytes(h) + payload


# ---- xImage: where the loader's gunzip reads from --------------------------------------------
def find_gzip(payload, load):
    for i in range(0, min(len(payload), 0x400) - 16, 4):
        w = struct.unpack_from('<IIII', payload, i)
        if (w[0] >> 16 == 0x3c04 and w[1] >> 16 == 0x2484 and w[2] >> 16 == 0x3c05 and w[3] >> 16 == 0x34a5):
            lo = w[1] & 0xffff
            lo = lo - 0x10000 if lo & 0x8000 else lo
            start = ((w[0] & 0xffff) << 16) + lo
            length = ((w[2] & 0xffff) << 16) | (w[3] & 0xffff)
            off = start - load
            if 0 < off < len(payload) and payload[off:off + 3] == b'\x1f\x8b\x08' and off + length <= len(payload):
                return off, length, i
    raise Fail('the xImage loader does not say where its gzip data is (unknown loader)')


def gunzip_exact(g):
    if g[:3] != b'\x1f\x8b\x08':
        raise Fail('not gzip data')
    flg = g[3]
    if flg & ~0x08:
        raise Fail('gzip header with fields other than a file name (flags %#x)' % flg)
    p = 10
    if flg & 0x08:
        p = g.index(b'\0', 10) + 1
    d = zlib.decompressobj(-15)
    out = d.decompress(g[p:])
    if not d.eof:
        raise Fail('gzip data is cut short')
    end = len(g) - len(d.unused_data)
    if end + 8 != len(g):
        raise Fail('gzip data does not end where the loader says')
    crc, isize = struct.unpack_from('<II', g, end)
    if zlib.crc32(out) & 0xffffffff != crc or len(out) & 0xffffffff != isize:
        raise Fail('gzip CRC or size is wrong')
    return out, g[4:8]


def gzip_to_length(data, length, mtime):
    c = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
    body = c.compress(data) + c.flush()
    base = b'vmlinux.bin'
    pad = length - (10 + 1 + len(body) + 8) - len(base)
    if pad < 0:
        raise Fail('the rebuilt kernel does not fit: its gzip data is %d bytes too long' % -pad)
    name = base + b' ' * pad
    out = b'\x1f\x8b\x08\x08' + mtime + b'\x02\x03' + name + b'\0' + body + struct.pack('<II', zlib.crc32(data) & 0xffffffff, len(data) & 0xffffffff)
    assert len(out) == length
    return out


# ---- vmlinux: the built-in initramfs ---------------------------------------------------------
def find_initramfs(v):
    """(start, length, size_offset) of the XZ initramfs: the stream whose length is stored right
    after it, at the next 8-byte boundary."""
    found = None
    i = v.find(XZ_MAGIC)
    while i >= 0:
        flags = v[i + 6:i + 8]
        if zlib.crc32(flags) & 0xffffffff == u32le(v, i + 8):
            j = v.find(b'YZ', i + 24)
            while j >= 0 and j < len(v) - 8:
                end = j + 2
                # the size word: at the next 8-byte boundary, or (after a rebuild that made the
                # stream shorter) after the zeros that fill the rest of the old room
                so = (end + 3) & ~3
                while so + 4 <= len(v) and so - end < (1 << 20) and u32le(v, so) == 0:
                    so += 4
                if (end - i) % 4 == 0 and so % 8 == 0 and so + 4 <= len(v) and u32le(v, so) == end - i \
                        and v[end - 4:end - 2] == flags \
                        and zlib.crc32(v[end - 8:end - 2]) & 0xffffffff == u32le(v, end - 12):
                    if found:
                        raise Fail('more than one candidate initramfs')
                    found = (i, end - i, so)
                    break
                j = v.find(b'YZ', j + 1)
        i = v.find(XZ_MAGIC, i + 1)
    if not found:
        raise Fail('no XZ initramfs with its size after it in vmlinux')
    if v[found[0] + 7] != 0x01:
        raise Fail('the initramfs does not use a CRC32 check')
    return found


def run_xz(args, data, opts):
    xz = opts.get('xz')
    tmp = opts.get('tmp') or '.'
    src = os.path.join(tmp, 'kimage-in.%d' % os.getpid())
    dst = os.path.join(tmp, 'kimage-out.%d' % os.getpid())
    try:
        with open(src, 'wb') as f:
            f.write(data)
        del data
        with open(src, 'rb') as fi, open(dst, 'wb') as fo:
            r = subprocess.call([xz] + args, stdin=fi, stdout=fo)
        if r != 0:
            raise Fail('%s %s failed (exit %d)' % (xz, ' '.join(args), r))
        with open(dst, 'rb') as f:
            return f.read()
    finally:
        for p in (src, dst):
            try:
                os.unlink(p)
            except OSError:
                pass


def unxz(blob, opts):
    if not opts.get('xz') and lzma:
        return lzma.LZMADecompressor(format=lzma.FORMAT_XZ).decompress(blob)
    return run_xz(['-d', '-c', '--single-stream'], blob, opts)


def mkxz(data, opts):
    if not opts.get('xz') and lzma:
        return lzma.compress(data, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32,
                             filters=[{'id': lzma.FILTER_LZMA2, 'preset': 6, 'dict_size': 4 << 20, 'lc': 0, 'lp': 2, 'pb': 2}])
    return run_xz(['-z', '-c'] + XZ_OPTS, data, opts)


# ---- newc cpio -----------------------------------------------------------------------------
def cpio_entries(c):
    """[(name, mode, data_offset, size)] and the offset after the TRAILER entry."""
    out = []
    p = 0
    while True:
        if c[p:p + 6] != b'070701':
            raise Fail('initramfs: no newc header at %#x' % p)
        f = [int(c[p + 6 + 8 * k:p + 14 + 8 * k], 16) for k in range(13)]
        mode, fsize, nsize = f[1], f[6], f[11]
        name = c[p + 110:p + 110 + nsize - 1].decode('latin-1')
        dp = (p + 110 + nsize + 3) & ~3
        if name == 'TRAILER!!!':
            return out, dp
        out.append((name, mode, dp, fsize))
        p = (dp + fsize + 3) & ~3


def cpio_entry(name, mode, data=b'', ino=0):
    nb = name.encode() + b'\0'
    h = '070701' + ''.join('%08X' % x for x in (ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(nb), 0))
    e = h.encode() + nb
    e += b'\0' * ((4 - len(e) % 4) % 4)
    e += data
    e += b'\0' * ((4 - len(e) % 4) % 4)
    return e


def make_cpio(items):
    out = b''
    for n, (name, mode, data) in enumerate(items):
        out += cpio_entry(name, mode, data, ino=0x6b660000 + n)
    out += cpio_entry('TRAILER!!!', 0)
    out += b'\0' * ((512 - len(out) % 512) % 512)
    return out


# ---- the whole image -----------------------------------------------------------------------
def open_image(path, opts, need_cpio=True):
    d = open(path, 'rb').read()
    u = parse_uimage(d)
    goff, glen, at = find_gzip(u['payload'], u['load'])
    v, mtime = gunzip_exact(u['payload'][goff:goff + glen])
    s, n, so = find_initramfs(v)
    r = dict(u=u, goff=goff, glen=glen, loader_at=at, v=v, mtime=mtime, irfs=(s, n, so), file_len=64 + u['size'])
    if need_cpio:
        c = unxz(v[s:s + n], opts)
        ents, tend = cpio_entries(c)
        p = tend
        while True:                     # further archives after the first (ours, after a build)
            while p < len(c) and c[p] == 0:
                p += 1
            if p >= len(c):
                break
            if c[p:p + 6] != b'070701' or p % 4:
                raise Fail('initramfs: data after the last archive')
            e2, t2 = cpio_entries(c[p:])
            ents += [(nm, md, p + dp, sz) for nm, md, dp, sz in e2]
            p += t2
        r.update(cpio=c, entries=ents)
    return r


def cmd_info(path, opts):
    r = open_image(path, opts)
    u = r['u']
    s, n, so = r['irfs']
    names = {e[0]: e for e in r['entries']}
    ver = None
    if 'k1fix/VERSION' in names:
        _, _, dp, sz = names['k1fix/VERSION']
        ver = r['cpio'][dp:dp + sz].decode('latin-1').strip()
    print('uimage_name=%s' % u['name'])
    print('uimage_size=%d' % r['file_len'])
    print('load=%#x' % u['load'])
    print('gzip_offset=%#x gzip_length=%d' % (r['goff'], r['glen']))
    print('vmlinux_length=%d' % len(r['v']))
    print('initramfs_offset=%#x initramfs_length=%d initramfs_size_at=%#x' % (s, n, so))
    print('cpio_length=%d entries=%d' % (len(r['cpio']), len(r['entries'])))
    print('k1fix=%s' % (ver or 'none'))
    print('sha256=%s' % hashlib.sha256(open(path, 'rb').read()[:r['file_len']]).hexdigest())


def cmd_extract(path, member, out, opts):
    r = open_image(path, opts)
    hit = [e for e in r['entries'] if e[0] == member.lstrip('/')]
    if not hit:
        raise Fail('no %s in the initramfs' % member)
    _, mode, dp, sz = hit[-1]
    with open(out, 'wb') as f:
        f.write(r['cpio'][dp:dp + sz])


def cmd_build(path, out, files, dirs, opts):
    r = open_image(path, opts)
    s, n, so = r['irfs']
    items = []
    for spec in dirs:
        dest, _, mode = spec.partition(':')
        items.append((dest.strip('/'), 0o040000 | int(mode or '755', 8), b''))
    for spec in files:
        dest, _, rest = spec.partition('=')
        src, _, mode = rest.partition(':')
        items.append((dest.strip('/'), 0o100000 | int(mode or '644', 8), open(src, 'rb').read()))
    if not items:
        raise Fail('nothing to add')
    c = r['cpio'] + make_cpio(items)
    r['cpio'] = None                    # memory: the printer has little to spare
    c_sha = hashlib.sha256(c).digest()
    c_len = len(c)
    blob = mkxz(c, opts)
    del c
    if len(blob) > n:
        raise Fail('the new initramfs is %d bytes longer than the room for it' % (len(blob) - n))
    v = bytearray(r['v'])
    v[s:s + n] = blob + b'\0' * (n - len(blob))
    struct.pack_into('<I', v, so, len(blob))
    v = bytes(v)
    g = gzip_to_length(v, r['glen'], r['mtime'])
    p = r['u']['payload']
    payload = p[:r['goff']] + g + p[r['goff'] + r['glen']:]
    assert len(payload) == len(p)
    img = make_uimage(r['u']['header'], payload)
    tmp = out + '.new'
    with open(tmp, 'wb') as f:
        f.write(img)
    # check what was written, the long way: everything must come back out
    del v, g, payload, img
    chk = open_image(tmp, opts)
    if chk['v'][s:s + n] != blob + b'\0' * (n - len(blob)) or u32le(chk['v'], so) != len(blob) \
            or len(chk['cpio']) != c_len or hashlib.sha256(chk['cpio']).digest() != c_sha:
        raise Fail('the rebuilt image does not read back as built')
    if chk['v'][:s] != r['v'][:s] or chk['v'][so + 4:] != r['v'][so + 4:]:
        raise Fail('the rebuilt vmlinux differs outside the initramfs')
    os.rename(tmp, out)
    img = open(out, 'rb').read()
    print('built %s: %d bytes, initramfs %d -> %d bytes (room %d), %d files added' % (
        out, len(img), n, len(blob), n, len(items)))
    print('sha256=%s' % hashlib.sha256(img).hexdigest())


def main(argv):
    opts = {}
    files, dirs, pos = [], [], []
    it = iter(argv)
    for a in it:
        if a == '--xz':
            opts['xz'] = next(it)
        elif a == '--tmp':
            opts['tmp'] = next(it)
        elif a == '--file':
            files.append(next(it))
        elif a == '--dir':
            dirs.append(next(it))
        else:
            pos.append(a)
    if not opts.get('xz') and not lzma:
        opts['xz'] = shutil.which('xz') if hasattr(shutil, 'which') else 'xz'
        if not opts['xz']:
            raise Fail('no lzma module and no xz program (use --xz PATH)')
    if pos[:1] == ['info'] and len(pos) == 2:
        cmd_info(pos[1], opts)
    elif pos[:1] == ['extract'] and len(pos) == 4:
        cmd_extract(pos[1], pos[2], pos[3], opts)
    elif pos[:1] == ['build'] and len(pos) == 3:
        if not opts.get('tmp'):
            opts['tmp'] = os.path.dirname(os.path.abspath(pos[2]))
        cmd_build(pos[1], pos[2], files, dirs, opts)
    else:
        sys.stderr.write(__doc__ if __doc__ else 'usage: see the top of kimage.py\n')
        sys.stderr.write('usage: kimage.py info KERNEL | extract KERNEL PATH OUT | build KERNEL OUT --file DEST=SRC[:MODE] ... [--dir DEST[:MODE]] [--xz PATH] [--tmp DIR]\n')
        return 2
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except Fail as e:
        sys.stderr.write('kimage: %s\n' % e)
        sys.exit(1)
