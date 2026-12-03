#!/bin/sh
# k1-cfsc-fix installer: a reboot-proof fix for K1-family printers (X2000E mainboard: K1, K1 Max,
# K1C before 2025, K1 SE) on Creality's CFS-C firmware line, V1.1.0.27.20260428 or .20260703.
# SPDX-License-Identifier: GPL-2.0-only
#
# In a root shell on the printer (ssh), with the printer online:
#
#     wget -qO- https://raw.githubusercontent.com/destinal/k1-cfsc-fix/main/install.sh | sh
#
#   install.sh [install] [-y]           install, or bring an installation up to date
#   install.sh status                   what is installed, and whether the boot hook ran
#   install.sh uninstall [-y] [--clear-overlay]
#                                       start the original firmware slot again, remove our files
#                                       (the overlay's contents stay, unless --clear-overlay)
#   install.sh check                    only the checks of install; changes nothing
#   --ref BRANCH|TAG                    fetch the payload from that branch or tag (default main,
#                                       or $K1FIX_REF); e.g. ... | sh -s -- --ref installer
#
# What install does (README.md has the long version):
#   1. Checks: the board, the firmware (its kernel must be one of the two tested builds,
#      byte for byte), the partitions, the tools it needs, the clock. Anything else: it stops
#      and has changed nothing.
#   2. Downloads its files over verified HTTPS (Python's, with the printer's CA certificates)
#      and checks each one's SHA-256 against the list in this script.
#   3. rootfs_data (mmcblk0p9), unused on this firmware line, becomes the overlay as on the
#      1.3.x firmware: on the first install its old contents are saved as a .tar.gz in
#      /usr/data/k1-cfsc-fix/ and it is formatted; never again after that.
#   4. Rebuilds the printer's own kernel image with a boot hook in its initramfs, here on the
#      printer, and checks the result by unpacking it again.
#   5. Writes it into the other A/B firmware slot, after making that slot a copy of the running
#      one (boot logo image and system image), reading back every write. The running (original)
#      slot is not touched: it stays the way back.
#   6. Switches to that slot the way Creality's updater does (the ota record). With nocryboot
#      as the boot loader, the slot goes "on trial" (nocry's start counter): if it does not
#      come up and report success, nocryboot goes back to the original slot by itself.
set -u

VERSION=0.1.0
BUILD_DATE=20261202
REF=${K1FIX_REF:-main}            # the branch or tag of github.com/destinal/k1-cfsc-fix to fetch the payload from

DISK=/dev/mmcblk0
STATE=/usr/data/k1-cfsc-fix
TRIES=3

# The files it uses, with their SHA-256 (tools/update-sums.sh writes this list).
PAYLOAD_SUMS="
8effe727cf46dca3a535096d75f3dcebacf22661e9ce5f4722a27dd265949fa0 k1fix/after-deplibs.sh
002860c57cf9f2c3a425465bed0e48d0d0fbd8668f28234740d9ea70d43d6908 k1fix/confirm.sh
1704773afbf7ddb3ea5e61312a8e081f731130a4afcc12c1c5c56cbf7dddf623 k1fix/eth-dns.sh
1f4629e82224b7ab6937df33adcfe68983a0d4dfd0b6c1e22e8cd8d872425fe5 k1fix/eth.sh
de4a6da432203d28c95feb9e2d7f7116dcc05505dd6c9b0b71fd303f136ccf9c kimage.py
fbce1e042ab8953b442dd6572b35eaeafda3fe80c2ebb5f29c19c4a37011ffb7 linuxrc
9a2c3c5d8d1b976610f5411ac3a34afb5adc919b8a0c4aa70c68c47b5fcc350a mipsel/overlay.ko
0c7a7f212e7f2069686e8bbd82f3ef305d821668d4efb1305df9ba0a7fe34d82 mipsel/xz
"

# The firmware kernels it was tested with: SHA-256 of the whole uImage (64-byte header + data).
STOCK_KERNELS="
f2221c694cfb40973f1e92e00c9e745673de9a08243f7610e6f4f1bbc6f2eb96 V1.1.0.27.20260703
f42d3b0800cbdb9e0c32a16b0f8d1497686249f995b20bb2763162c42865a468 V1.1.0.27.20260428
"

export PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/apps/bin:/usr/apps/sbin:/usr/apps/usr/bin:/usr/apps/usr/sbin"
export LD_LIBRARY_PATH="/lib:/lib32:/usr/lib:/usr/lib32:/usr/apps/lib:/usr/apps/lib32:/usr/apps/usr/lib:/usr/apps/usr/lib32"

CMD=install; YES=; CLEAR=
NEXT=
for a in "$@"; do
    if [ "$NEXT" = ref ]; then REF=$a; NEXT=; continue; fi
    case "$a" in
        install|status|uninstall|check) CMD=$a ;;
        -y|--yes) YES=1 ;;
        --clear-overlay) CLEAR=1 ;;
        --ref) NEXT=ref ;;
        --ref=*) REF=${a#--ref=} ;;
        *) echo "usage: install.sh [install|status|uninstall|check] [-y] [--clear-overlay] [--ref BRANCH|TAG]" >&2; exit 2 ;;
    esac
done
case "$REF" in ""|*[!A-Za-z0-9._/-]*) echo "install.sh: bad --ref '$REF'" >&2; exit 2 ;; esac
# K1FIX_BASE (a folder) is for tests from a local copy; the payload's SHA-256 list is checked either way
BASE=${K1FIX_BASE:-https://raw.githubusercontent.com/destinal/k1-cfsc-fix/$REF/payload}

WORK=$STATE/work
CHANGED=
say() { printf '%s\n' "$*"; }
die() {
    printf '\nk1-cfsc-fix: %s\n' "$*" >&2
    if [ -z "$CHANGED" ]; then printf 'Nothing was changed.\n' >&2
    else printf 'The original firmware slot was not touched; see "Recovery" in the README.\n' >&2; fi
    cleanup; exit 1
}
cleanup() {
    [ -n "${P9MNT_OURS:-}" ] && umount "$P9MNT" 2>/dev/null
    rm -rf "$WORK"
    rmdir "$STATE" 2>/dev/null      # only if empty: a refused first run leaves nothing behind
    return 0
}
sha() { sha256sum | cut -c1-64; }
fresh() { sync; echo 3 > /proc/sys/vm/drop_caches 2>/dev/null; return 0; }
dev() { echo "${DISK}p$1"; }
sectors() { cat /sys/class/block/mmcblk0p$1/size; }
# the uImage at the start of a kernel partition: its length (header + data), or nothing
hex() { xxd -p | tr -d ' \n'; }       # this busybox's od has no -A/-t
uimage_len() {
    h=$(dd if="$1" bs=64 count=1 2>/dev/null | hex)
    [ "${h:0:8}" = 27051956 ] || return 1
    echo $(( 0x${h:24:8} + 64 ))
}
kernel_sha() { n=$(uimage_len "$1") || { echo none; return; }; dd if="$1" bs=1M count=8 2>/dev/null | head -c "$n" | sha; }
stock_name() { echo "$STOCK_KERNELS" | awk -v s="$1" '$1 == s { print $2 }'; }
active_slot() { if dd if="$(dev 1)" bs=1 count=11 2>/dev/null | grep -q '^ota:kernel2'; then echo B; else echo A; fi; }
kdev() { [ "$1" = A ] && dev 5 || dev 6; }
rdev() { [ "$1" = A ] && dev 3 || dev 4; }
sdev() { [ "$1" = A ] && dev 7 || dev 8; }
other() { [ "$1" = A ] && echo B || echo A; }
# a squashfs image's length (its superblock's bytes_used), rounded up to 4 KiB
squash_len() {
    [ "$(dd if="$1" bs=1 count=4 2>/dev/null)" = hsqs ] || return 1
    h=$(dd if="$1" bs=1 skip=40 count=4 2>/dev/null | hex)       # bytes_used, little-endian (< 4 GiB)
    n=$(( 0x${h:6:2}${h:4:2}${h:2:2}${h:0:2} ))
    [ "$(dd if="$1" bs=1 skip=44 count=4 2>/dev/null | hex)" = 00000000 ] && [ "$n" -gt 0 ] || return 1
    echo $(( (n + 4095) / 4096 * 4096 ))
}
# write FILE to DEV (from its start) and read it back
put() {
    dd if="$1" of="$2" bs=64k conv=fsync 2>/dev/null || return 1
    fresh
    [ "$(dd if="$2" bs=64k count=$(( ($(wc -c < "$1") + 65535) / 65536 )) 2>/dev/null | head -c "$(wc -c < "$1")" | sha)" = "$(sha < "$1")" ]
}
# copy LEN bytes from one partition to another, and read back
copy_part() {
    dd if="$1" of="$2" bs=1M count=$(( ($3 + 1048575) / 1048576 )) conv=fsync 2>/dev/null || return 1
    fresh
    [ "$(dd if="$1" bs=1M count=$(( ($3 + 1048575) / 1048576 )) 2>/dev/null | head -c "$3" | sha)" = \
      "$(dd if="$2" bs=1M count=$(( ($3 + 1048575) / 1048576 )) 2>/dev/null | head -c "$3" | sha)" ]
}
same_part() {
    [ "$(dd if="$1" bs=1M count=$(( ($3 + 1048575) / 1048576 )) 2>/dev/null | head -c "$3" | sha)" = \
      "$(dd if="$2" bs=1M count=$(( ($3 + 1048575) / 1048576 )) 2>/dev/null | head -c "$3" | sha)" ]
}
sector_text() {   # sector_text DEV N TEXT: one 512-byte sector with TEXT, the rest zero
    { printf '%s' "$3"; dd if=/dev/zero bs=512 count=1 2>/dev/null; } | head -c 512 > "$WORK/sector"
    dd if="$WORK/sector" of="$1" bs=512 seek="$2" count=1 conv=notrunc,fsync 2>/dev/null || return 1
    fresh
    dd if="$1" bs=512 skip="$2" count=1 2>/dev/null | cmp -s - "$WORK/sector"
}
nocryboot() {     # the loader at 0x4400 is nocryboot with the start counter
    dd if=$DISK bs=512 skip=34 count=48 2>/dev/null > "$WORK/loader" || return 1
    grep -qa 'nocryboot-loader' "$WORK/loader" && grep -qa 'nocryboot:try=' "$WORK/loader"
}
ask() {
    [ -n "$YES" ] && return 0
    printf '\n%s [y/N] ' "$1"
    read ans < /dev/tty 2>/dev/null || die "no terminal to ask at; run it with -y to go ahead without asking"
    case "$ans" in y|Y|yes|YES) return 0 ;; *) die "stopped at your request" ;; esac
}
py() { /usr/bin/python3 "$@"; }

# ---- what is where -------------------------------------------------------------------------
board_checks() {
    [ "$(id -u)" = 0 ] || die "this has to run as root"
    [ -b $DISK ] || die "no $DISK: this is not a printer's own system"
    for want in 1:ota 2:sn_mac 3:rtos 4:rtos2 5:kernel 6:kernel2 7:rootfs 8:rootfs2 9:rootfs_data 10:userdata; do
        n=${want%%:*}; name=${want#*:}
        grep -q "^PARTNAME=$name\$" /sys/class/block/mmcblk0p$n/uevent 2>/dev/null ||
            die "partition $n is not '$name': this is not the K1 family's layout"
    done
    grep -qi 'x2000' /proc/device-tree/compatible 2>/dev/null || grep -qi 'x2000' /proc/cpuinfo ||
        die "this is not an Ingenic X2000E board"
    ID=$(dd if="$(dev 2)" bs=512 count=1 2>/dev/null | tr '\000' '\n' | head -1)
    MODEL=$(echo "$ID" | cut -d';' -f3); BOARD=$(echo "$ID" | cut -d';' -f4)
    case "$BOARD" in CR4CU220812S10|CR4CU220812S11|CR4CU220812S12) ;; *) die "mainboard '$BOARD' is not one of the K1 family's (CR4CU220812S10/S11/S12)" ;; esac
    case "$MODEL" in "CR-K1"|"CR-K1 Max"|"CR-K1C"|"CR-K1 SE") ;; *) die "printer model '$MODEL' is not a K1, K1 Max, K1C or K1 SE" ;; esac
    grep -q 'V1.1.0.27\|1\.1\.0\.27' /etc/version 2>/dev/null || die "this is not the CFS-C firmware line (/etc/version: $(cat /etc/version 2>/dev/null))"
    for t in dd xxd awk grep sed tr cut head wc cmp sha256sum tar gzip gunzip mke2fs e2fsck mount umount sync; do
        command -v $t >/dev/null 2>&1 || die "this system has no '$t'"
    done
    [ -x /usr/bin/python3 ] && py -c 'import zlib, hashlib, struct, ssl, urllib.request' 2>/dev/null ||
        die "this system has no usable python3 (zlib, hashlib, ssl)"
}

# which slot holds the original firmware (S) and which one gets the fix (F)
find_slots() {
    ACT=$(active_slot)
    ACT_SHA=$(kernel_sha "$(kdev $ACT)")
    OTH_SHA=$(kernel_sha "$(kdev $(other $ACT))")
    if [ -n "$(stock_name "$ACT_SHA")" ]; then
        S=$ACT; F=$(other $ACT); S_SHA=$ACT_SHA
    elif [ -n "$(stock_name "$OTH_SHA")" ] && [ "$(sed -n 's/^fix_sha=//p' $STATE/state 2>/dev/null)" = "$ACT_SHA" ]; then
        S=$(other $ACT); F=$ACT; S_SHA=$OTH_SHA          # running our own kernel already
    else
        return 1
    fi
    FW=$(stock_name "$S_SHA")
}

# rootfs_data: where it is mounted (by our boot hook on /overlay, or here)
P9MNT=; P9MNT_OURS=
p9_mount() {
    if grep -q '^/dev/mmcblk0p9 /overlay ext4 ' /proc/mounts; then P9MNT=/overlay; return 0; fi
    P9MNT=/tmp/k1fix-p9; mkdir -p $P9MNT
    mount -t ext4 "$(dev 9)" $P9MNT 2>/dev/null && P9MNT_OURS=1
}
p9_umount() { [ -n "$P9MNT_OURS" ] && umount $P9MNT; P9MNT_OURS=; }

# ---- downloads -------------------------------------------------------------------------------
clock_ok() { [ "$(date +%Y%m%d)" -ge "$BUILD_DATE" ] 2>/dev/null; }
sync_clock() {
    clock_ok && return 0
    say "The clock says $(date); setting it from the network first (verified HTTPS needs it)."
    # the Date header of a plain-HTTP answer (a redirect, not followed: it would need TLS, which
    # needs the date); it only sets the clock, the downloads are still verified against the CAs
    d=$(py -c '
import http.client, email.utils, time
c = http.client.HTTPConnection("raw.githubusercontent.com", 80, timeout=30)
c.request("HEAD", "/")
h = c.getresponse().getheader("Date")
print(time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(email.utils.parsedate_to_datetime(h).timestamp())))
' 2>/dev/null)
    [ -n "$d" ] && date -u -s "$d" >/dev/null 2>&1
    clock_ok || die "the clock is wrong ($(date)) and could not be set; without the right date the downloads cannot be verified. Is the printer online? (On Ethernet alone this firmware has no DNS: join Wi-Fi first.)"
}
fetch() {   # fetch NAME: into $WORK/payload/NAME, checked
    mkdir -p "$(dirname "$WORK/payload/$1")"
    case "$BASE" in
        https://*) py -c '
import sys, urllib.request
r = urllib.request.urlopen(sys.argv[1], timeout=120)
open(sys.argv[2], "wb").write(r.read())' "$BASE/$1" "$WORK/payload/$1" 2>"$WORK/err" ||
            die "the download of $1 failed: $(tail -1 "$WORK/err")" ;;
        /*) cp "$BASE/$1" "$WORK/payload/$1" || die "no $BASE/$1" ;;
        *) die "K1FIX_BASE must be an https:// address or a folder" ;;
    esac
    want=$(echo "$PAYLOAD_SUMS" | awk -v n="$1" '$2 == n { print $1 }')
    [ -n "$want" ] || die "$1 is not in this script's list"
    [ "$(sha < "$WORK/payload/$1")" = "$want" ] || die "the download of $1 is damaged or not the expected file (SHA-256 differs)"
}
fetch_all() {
    case "$BASE" in https://*) sync_clock ;; esac
    for f in $(echo "$PAYLOAD_SUMS" | awk 'NF == 2 { print $2 }'); do fetch "$f"; done
    chmod 755 "$WORK/payload/mipsel/xz"
    say "Downloaded and checked: $(echo "$PAYLOAD_SUMS" | awk 'NF == 2' | wc -l) files."
}

# ---- the kernel ------------------------------------------------------------------------------
build_kernel() {
    n=$(uimage_len "$(kdev $S)")
    dd if="$(kdev $S)" bs=1M count=8 2>/dev/null | head -c "$n" > "$WORK/stock.bin"
    [ "$(sha < "$WORK/stock.bin")" = "$S_SHA" ] || die "the original kernel did not read back the same"
    K="py $WORK/payload/kimage.py --xz $WORK/payload/mipsel/xz --tmp $WORK"
    $K extract "$WORK/stock.bin" bin/seed.sh "$WORK/seed.orig" || die "could not read the initramfs of the original kernel"
    [ "$(grep -c '^    mount_do_deplibs$' "$WORK/seed.orig")" = 1 ] || die "seed.sh is not the one this was tested with"
    sed 's|^    mount_do_deplibs$|    mount_do_deplibs\n    [ -f /k1fix/after-deplibs.sh ] \&\& . /k1fix/after-deplibs.sh|' "$WORK/seed.orig" > "$WORK/seed.sh"
    [ "$(grep -c 'k1fix/after-deplibs.sh' "$WORK/seed.sh")" = 1 ] || die "could not add the hook to seed.sh"
    echo "k1-cfsc-fix $VERSION" > "$WORK/VERSION"
    say "Rebuilding the kernel image with the boot hook (a few minutes)..."
    P=$WORK/payload
    $K build "$WORK/stock.bin" "$WORK/kernel.new" --dir k1fix \
        --file linuxrc=$P/linuxrc:755 --file bin/seed.sh=$WORK/seed.sh:755 \
        --file k1fix/after-deplibs.sh=$P/k1fix/after-deplibs.sh:644 --file k1fix/eth.sh=$P/k1fix/eth.sh:755 \
        --file k1fix/eth-dns.sh=$P/k1fix/eth-dns.sh:755 --file k1fix/confirm.sh=$P/k1fix/confirm.sh:755 \
        --file k1fix/VERSION=$WORK/VERSION:644 > "$WORK/build.log" 2>&1 || die "rebuilding the kernel failed: $(tail -1 "$WORK/build.log")"
    # the check, once more and separately: everything comes back out of the new image
    $K info "$WORK/kernel.new" > "$WORK/info" 2>&1 || die "the rebuilt kernel does not read back: $(tail -1 "$WORK/info")"
    grep -q "^k1fix=k1-cfsc-fix $VERSION\$" "$WORK/info" || die "the rebuilt kernel does not carry the hook"
    $K extract "$WORK/kernel.new" bin/seed.sh "$WORK/seed.chk" && cmp -s "$WORK/seed.chk" "$WORK/seed.sh" || die "the rebuilt kernel's seed.sh is not the one added"
    [ "$(wc -c < "$WORK/kernel.new")" -le $(( $(sectors 5) * 512 )) ] || die "the rebuilt kernel does not fit the partition"
    FIX_SHA=$(sha < "$WORK/kernel.new")
}

# ---- commands --------------------------------------------------------------------------------
do_status() {
    board_checks
    mkdir -p "$WORK"
    ACT=$(active_slot)
    say "k1-cfsc-fix $VERSION. Printer: $MODEL ($BOARD), $(cat /etc/version 2>/dev/null)"
    for s in A B; do
        k=$(kernel_sha "$(kdev $s)"); what=$(stock_name "$k")
        [ -z "$what" ] && [ "$(sed -n 's/^fix_sha=//p' $STATE/state 2>/dev/null)" = "$k" ] && what="with the k1-cfsc-fix boot hook"
        say "  slot $s$( [ $s = $ACT ] && echo ' (starts)'): kernel ${what:-unknown (${k:0:16})}"
    done
    if nocryboot; then
        note=$(dd if="$(dev 1)" bs=512 skip=1 count=1 2>/dev/null | tr '\000' '\n' | head -1)
        say "  boot loader: nocryboot with the start counter${note:+; note: $note}"
    else say "  boot loader: not nocryboot (no automatic way back from a slot that does not start)"; fi
    if grep -q '^overlay / overlay ' /proc/mounts; then
        say "  this boot: the hook ran; overlay on / and $(grep -c '^overlay /usr/deplibs overlay ' /proc/mounts | sed 's/1/on \/usr\/deplibs/;s/0/NOT on \/usr\/deplibs/')"
        sed 's/^/    /' /overlay/k1fix/last-boot 2>/dev/null
    elif [ -n "$(stock_name "$(kernel_sha "$(kdev $ACT)")")" ]; then
        say "  this boot: the original firmware slot is running, without the hook (after an uninstall or a"
        say "  firmware update; run the installer again to switch to the fix)"
    else say "  this boot: no overlay (the hook did not run, or found something wrong: dmesg | grep k1-cfsc-fix)"; fi
    [ -e /sys/class/net/eth0 ] && say "  eth0: MAC $(cat /sys/class/net/eth0/address), link $(cat /sys/class/net/eth0/carrier 2>/dev/null)"
    [ -f $STATE/eth.log ] && { say "  Ethernet service, last lines:"; tail -3 $STATE/eth.log | sed 's/^/    /'; }
    rm -rf "$WORK"
}

do_install() {
    say "k1-cfsc-fix $VERSION: checking..."
    board_checks
    rm -rf "$WORK"; mkdir -p "$WORK" || die "cannot create $WORK"
    find_slots || die "neither firmware slot holds a kernel of the tested builds ($(echo "$STOCK_KERNELS" | awk 'NF { printf "%s ", $2 }')) with the other one ours; this firmware has not been tested with this fix"
    say "Printer: $MODEL ($BOARD). Original firmware $FW in slot $S; the fix goes into slot $F."
    avail=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
    [ "${avail:-0}" -ge 110 ] || die "only ${avail} MiB of memory free; rebuilding the kernel needs about 110 MiB. Stop Klipper first: /etc/appetc/init.d/CS55klipper_service stop"
    free=$(df -m /usr/data | awk 'NR == 2 { print $4 }')
    [ "${free:-0}" -ge 100 ] || die "only ${free} MiB free in /usr/data; 100 MiB are needed"
    NB=; nocryboot && NB=1
    fetch_all
    [ "$CMD" = check ] && { say "Checked only; nothing was changed."; cleanup; exit 0; }

    say ""
    say "About to:"
    p9_mount || true
    if [ -f $STATE/overlay-cleared ] || [ -f "$P9MNT/k1fix/cleared-once" ]; then
        say "  - keep rootfs_data (the overlay) as it is; add the boot hook's files"
    else
        say "  - save what rootfs_data (mmcblk0p9) holds now into $STATE/, then format it as the overlay"
        say "    (it may hold the 1.3.x firmware's overlay and old mods; it is only done this once)"
    fi
    p9_umount
    [ "$F" != "$ACT" ] && say "  - make slot $F a copy of slot $S (boot logo and system images) where it differs"
    say "  - write a rebuilt kernel with the boot hook into slot $F, read back"
    if [ -n "$NB" ]; then
        say "  - start slot $F on trial ($TRIES starts): nocryboot goes back to slot $S by itself"
        say "    if slot $F does not come up and report success"
    else
        say "  - start slot $F at the next power-on"
        say ""
        say "WARNING: this printer's boot loader is Creality's, which has no way back from a firmware"
        say "slot that does not start. If the rebuilt kernel did not start, the printer would restart"
        say "over and over (or stay dark) until it is put into USB boot mode (the BOOT button on the"
        say "mainboard) and repaired from a computer with nocry. Recommended first: nocryboot and"
        say "nocry-rescue, nocry's boot"
        say "loader with a start counter and a rescue system on the printer:"
        say "    https://github.com/destinal/nocry  (README: \"Rescue system on the printer\")"
        say "With it, this installer puts the new slot on trial and the printer returns to the"
        say "original slot by itself after $TRIES failed starts."
    fi
    say "Slot $S, your settings in /usr/data and the identity record are not touched."
    ask "Go ahead?"

    # 1. rootfs_data
    CHANGED=1
    p9_mount || true
    if [ ! -f $STATE/overlay-cleared ] && [ ! -f "$P9MNT/k1fix/cleared-once" ]; then
        if [ -n "$P9MNT_OURS" ]; then
            # nocry's own boot-success reporter (nocry slots --try) is kept across the clear
            [ -f $P9MNT/upper/etc/init.d/S98nocryboot ] && cp -p $P9MNT/upper/etc/init.d/S98nocryboot "$WORK/S98nocryboot"
            if [ -n "$(ls -A $P9MNT 2>/dev/null | grep -v '^lost+found$')" ]; then
                b=$STATE/rootfs_data-before-k1-cfsc-fix-$(date +%Y%m%d-%H%M%S).tar.gz
                say "Saving rootfs_data's old contents to $b ..."
                (cd $P9MNT && tar cf - .) 2>"$WORK/err" | gzip > "$b" && gzip -t "$b" &&
                    gunzip -c "$b" | tar tf - > "$WORK/list" 2>>"$WORK/err" && [ -s "$WORK/list" ] ||
                    die "could not save rootfs_data's contents: $(tail -1 "$WORK/err")"
                say "  saved $(wc -l < "$WORK/list") entries."
            fi
            p9_umount
        fi
        say "Formatting rootfs_data (ext4)..."
        mke2fs -F -q -t ext4 -L rootfs_data "$(dev 9)" > "$WORK/err" 2>&1 || die "formatting rootfs_data failed: $(tail -1 "$WORK/err")"
        p9_mount || die "rootfs_data does not mount after formatting"
        mkdir -p $P9MNT/k1fix $P9MNT/upper $P9MNT/work
        if [ -f "$WORK/S98nocryboot" ]; then
            mkdir -p $P9MNT/upper/etc/init.d && cp -p "$WORK/S98nocryboot" $P9MNT/upper/etc/init.d/S98nocryboot &&
                say "  kept nocry's upper/etc/init.d/S98nocryboot"
        fi
        date > $P9MNT/k1fix/cleared-once; date > $STATE/overlay-cleared
    fi
    [ -n "$P9MNT" ] && grep -q " $P9MNT ext4 " /proc/mounts || die "rootfs_data is not mounted"
    mkdir -p $P9MNT/k1fix $P9MNT/upper $P9MNT/work
    cp "$WORK/payload/mipsel/overlay.ko" $P9MNT/k1fix/overlay.ko.new && mv $P9MNT/k1fix/overlay.ko.new $P9MNT/k1fix/overlay.ko && sync &&
        [ "$(sha < $P9MNT/k1fix/overlay.ko)" = "$(sha < "$WORK/payload/mipsel/overlay.ko")" ] || die "could not store overlay.ko on rootfs_data"
    rm -f $P9MNT/k1fix/disabled
    echo "k1-cfsc-fix $VERSION installed $(date)" > $P9MNT/k1fix/installed; sync
    p9_umount

    # 2. the kernel
    build_kernel

    # 3. slot F: complete, then the kernel
    if [ "$F" != "$ACT" ]; then
        rl=$(( $(sectors 3) * 512 ))
        if ! same_part "$(rdev $S)" "$(rdev $F)" $rl; then
            say "Copying the boot logo image (rtos) of slot $S to slot $F..."
            copy_part "$(rdev $S)" "$(rdev $F)" $rl || die "copying the boot logo image failed (slot $F is incomplete; slot $S still starts)"
        fi
        sl=$(squash_len "$(sdev $S)") || die "slot $S has no squashfs system image"
        if ! same_part "$(sdev $S)" "$(sdev $F)" $sl; then
            say "Copying the system image of slot $S to slot $F ($((sl >> 20)) MiB)..."
            copy_part "$(sdev $S)" "$(sdev $F)" $sl || die "copying the system image failed (slot $F is incomplete; slot $S still starts)"
        fi
    else
        same_part "$(rdev $S)" "$(rdev $F)" $(( $(sectors 3) * 512 )) && sl=$(squash_len "$(sdev $S)") &&
            same_part "$(sdev $S)" "$(sdev $F)" $sl || die "the running slot $F no longer matches slot $S; uninstall first"
    fi
    say "Writing the rebuilt kernel to slot $F..."
    put "$WORK/kernel.new" "$(kdev $F)" || die "the kernel in slot $F did not read back as written"

    # 4. the switch
    if [ -n "$NB" ]; then
        sector_text "$(dev 1)" 1 "nocryboot:try=$F:left=$TRIES
" || die "could not write nocryboot's trial note"
    fi
    if [ "$ACT" != "$F" ]; then
        [ $F = B ] && rec='ota:kernel2
' || rec='ota:kernel
'
        sector_text "$(dev 1)" 0 "$rec" || die "could not write the ota record"
    fi
    { echo "version=$VERSION"; echo "stock_slot=$S"; echo "fix_slot=$F"; echo "stock_sha=$S_SHA"; echo "fix_sha=$FIX_SHA"
      echo "firmware=$FW"; echo "installed=$(date)"; } > $STATE/state
    sync
    cleanup
    say ""
    say "Done. Slot $F starts at the next power-on, with the boot hook. Switch the printer off and on"
    say "(a power cycle; it is safest from the switch)."
    say "Afterwards: sh install.sh status   (or: wget -qO- .../install.sh | sh -s status)"
    say ""
    say "If it does not come back:"
    if [ -n "$NB" ]; then
        say "  switch it off and on again, up to $TRIES times: nocryboot then starts slot $S, the original."
    else
        say "  hold the BOOT button on the mainboard while switching on (USB boot mode), connect it to a"
        say "  computer by USB and run: nocry slots --set $(echo $S | tr AB ab)   (https://github.com/destinal/nocry)."
        say "  That starts slot $S, the original firmware, which this installer did not touch."
    fi
}

do_uninstall() {
    board_checks
    mkdir -p "$WORK"
    ACT=$(active_slot)
    find_slots || die "neither slot holds a kernel of the tested builds; nothing to go back to"
    [ -f $STATE/state ] || [ "$ACT" = "$S" ] || die "no installation found"
    say "About to:"
    [ "$ACT" != "$S" ] && say "  - start slot $S (the original firmware $FW) at the next power-on"
    say "  - put the original kernel into slot $F as well (both slots stock)"
    say "  - remove the boot hook's files from rootfs_data and $STATE"
    if [ -n "$CLEAR" ]; then say "  - clear the overlay's contents (rootfs_data)"; else say "  - leave the overlay's contents (rootfs_data/upper, rootfs_data/deplibs)"; fi
    ask "Go ahead?"
    CHANGED=1
    dd if="$(kdev $S)" bs=1M count=8 2>/dev/null | head -c "$(uimage_len "$(kdev $S)")" > "$WORK/stock.bin"
    [ "$(sha < "$WORK/stock.bin")" = "$S_SHA" ] || die "the original kernel did not read back the same"
    note=$(dd if="$(dev 1)" bs=512 skip=1 count=1 2>/dev/null | tr '\000' '\n' | head -1)
    case "$note" in nocryboot:*) sector_text "$(dev 1)" 1 "" || die "could not clear nocryboot's note" ;; esac
    if [ "$ACT" != "$S" ]; then
        [ $S = B ] && rec='ota:kernel2
' || rec='ota:kernel
'
        sector_text "$(dev 1)" 0 "$rec" || die "could not write the ota record"
    fi
    # slot F's kernel partition is not in use even while slot F runs (the kernel is in memory)
    put "$WORK/stock.bin" "$(kdev $F)" || die "the original kernel did not read back in slot $F (slot $S starts either way)"
    if p9_mount; then
        rm -rf $P9MNT/k1fix/overlay.ko $P9MNT/k1fix/installed $P9MNT/k1fix/last-boot
        g=$P9MNT/deplibs/upper/apps/module_driver/soc_mac_driver.sh
        [ -f $g ] && grep -q '^# k1-cfsc-fix: generated' $g && rm -f $g
        rm -f $P9MNT/deplibs/upper/apps/usr/bin/udhcpc_eth.sh.d/50-k1fix-dns
        if [ -n "$CLEAR" ]; then rm -rf $P9MNT/upper $P9MNT/work $P9MNT/deplibs; mkdir -p $P9MNT/upper $P9MNT/work; fi
        sync; p9_umount
    fi
    rm -f $STATE/state $STATE/eth.log
    cleanup
    say "Done. Switch the printer off and on: slot $S, the original firmware, starts without the hook."
    say "Kept: $STATE/overlay-cleared (a new install will not clear rootfs_data again) and any backup there."
}

case "$CMD" in
    status) do_status ;;
    uninstall) do_uninstall ;;
    install|check) do_install ;;
esac
