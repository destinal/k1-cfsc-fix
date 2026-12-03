#!/bin/sh
# k1-cfsc-fix: report a successful start to nocryboot, in nocry's own way (nocry's
# docs/nocryboot.md, "Count of starts (trial)"; its script data/nocryboot-confirm.sh).
#
# When a slot is on trial, nocryboot keeps "nocryboot:try=<A|B>:left=<n>" in the second sector
# of the ota partition and counts each start down; erasing that sector tells it the slot works.
# nocry's own report script lives in rootfs_data's overlay (upper/etc/init.d/S98nocryboot); this
# one is part of the kernel's initramfs and runs only when this boot hook ran: the overlay is on
# /, the trial names the slot that started, and the system has stayed up for 45 seconds.
# SPDX-License-Identifier: GPL-2.0-only
LOG=/usr/data/nocryboot-confirm.log

ota_dev() {
    for p in /sys/block/mmcblk0/mmcblk0p*; do
        if grep -q '^PARTNAME=ota$' "$p/uevent" 2>/dev/null; then echo "/dev/${p##*/}"; return; fi
    done
    echo /dev/mmcblk0p1
}

confirm() {
    trap '' HUP
    sleep 45
    grep -q '^overlay / overlay ' /proc/mounts || return 0
    dev=$(ota_dev)
    if dd if="$dev" bs=1 count=11 2>/dev/null | grep -q '^ota:kernel2'; then slot=B; else slot=A; fi
    note=$(dd if="$dev" bs=1 skip=512 count=22 2>/dev/null)
    case "$note" in
      "nocryboot:try=$slot:"*)
        dd if=/dev/zero of="$dev" bs=512 seek=1 count=1 conv=notrunc 2>/dev/null
        sync
        echo "$(date) $dev: '$note' -> reported success (k1-cfsc-fix boot hook, slot $slot)" >> "$LOG" 2>/dev/null
        ;;
    esac
}

case "$1" in
  start) setsid sh "$0" run </dev/null >/dev/null 2>&1 & ;;
  run) confirm ;;
esac
exit 0
