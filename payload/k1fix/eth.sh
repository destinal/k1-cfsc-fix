#!/bin/sh
# k1-cfsc-fix: the K1 Max's Ethernet on the CFS-C firmware.
#   eth.sh mac       print eth0's fixed MAC (the rule below), nothing if there is none
#   eth.sh service   start the watcher in the background (at boot, from stage 2)
#   eth.sh watch     the watcher itself: after every Klipper start, once its MCU power cycle
#                    is over, re-initialise Ethernet if the link has gone
#   eth.sh now       re-initialise Ethernet once, now
#
# Why: Klipper's start-up check (check_fw.py) power-cycles the MCU pins PB28/PA07 at every
# Klipper start; on the K1 Max that leaves the Ethernet PHY linked but deaf until it is reset,
# which a driver rebind does. Never unbind while eth0 is up: the driver frees its MDIO bus
# before it closes the interface (use after free). Creality's Ethernet monitor is stopped
# first, so it does not bring the new eth0 up before its MAC is set.
#
# The MAC: /usr/data/eth_macaddr.txt if present (12 hex digits, colons allowed); otherwise the
# printer's own MAC from its identity record (the About screen's, `get_sn_mac.sh mac`), unchanged.
# On the CFS-C line Wi-Fi does not use it (Wi-Fi takes /usr/data/macaddr.txt, a random
# d0:31:10:.. address); on 1.3.x Wi-Fi did, so it is the address the owner's router may know.
# Only if Wi-Fi uses it after all (wlan0's MAC or macaddr.txt is the same) is the locally
# administered variant used (first byte | 0x02, or bit 0x04 flipped if that was set already).
# SPDX-License-Identifier: GPL-2.0-only

export PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/apps/bin:/usr/apps/sbin:/usr/apps/usr/bin:/usr/apps/usr/sbin"
export LD_LIBRARY_PATH="/lib:/lib32:/usr/lib:/usr/lib32:/usr/apps/lib:/usr/apps/lib32:/usr/apps/usr/lib:/usr/apps/usr/lib32"
IF=eth0
DEV=stmmaceth.0
DRV=/sys/bus/platform/drivers/stmmaceth
LOGDIR=/usr/data/k1-cfsc-fix
LOG=$LOGDIR/eth.log
KLIPPY_LOG=/usr/data/printer_data/logs/klippy.log

log() { mkdir -p $LOGDIR 2>/dev/null; echo "$(date '+%F %T') $*" >> "$LOG"; echo "$*"; }

hex12() { tr 'A-F' 'a-f' | sed 's/[^0-9a-f]//g'; }
fixed_mac() {
    want=$(head -n 1 /usr/data/eth_macaddr.txt 2>/dev/null | hex12)
    if [ ${#want} -eq 12 ]; then
        echo "${want:0:2}:${want:2:2}:${want:4:2}:${want:6:2}:${want:8:2}:${want:10:2}"; return 0
    fi
    own=$(get_sn_mac.sh mac 2>/dev/null | hex12)
    [ ${#own} -eq 12 ] && [ "$own" != 000000000000 ] || return 1
    wifi=$(cat /sys/class/net/wlan0/address 2>/dev/null | hex12)
    wtxt=$(head -n 1 /usr/data/macaddr.txt 2>/dev/null | hex12)
    first=${own:0:2}
    if [ $(( 0x$first & 1 )) = 1 ] || [ "$own" = "$wifi" ] || [ "$own" = "$wtxt" ]; then
        # not usable as it is (multicast, or Wi-Fi uses it): the locally administered variant
        first=$(printf '%02x' $(( 0x$first & 0xfe | 2 )))
        [ "$first" = "${own:0:2}" ] && first=$(printf '%02x' $(( 0x$first ^ 4 )))
    fi
    echo "$first:${own:2:2}:${own:4:2}:${own:6:2}:${own:8:2}:${own:10:2}"
}

stop_dhcp() {
    /etc/appetc/init.d/S55eth_monitor stop >/dev/null 2>&1
    for p in $(ps | grep "udhcpc -i $IF" | grep -v grep | awk '{print $1}'); do kill "$p"; done
}

start_dhcp() { /etc/appetc/init.d/S55eth_monitor start >/dev/null 2>&1; }

apply_mac() {                                           # with eth0 down and nothing to bring it up
    mac=$(fixed_mac) || { log "no MAC found; $IF's MAC left as it is"; return 0; }
    [ "$(cat /sys/class/net/$IF/address 2>/dev/null)" = "$mac" ] && return 0
    ip link set $IF down
    ip link set $IF address "$mac"
    if [ "$(cat /sys/class/net/$IF/address 2>/dev/null)" = "$mac" ]; then log "$IF MAC set to $mac"
    else log "could not set $IF's MAC to $mac (it is $(cat /sys/class/net/$IF/address 2>/dev/null))"; fi
}

reinit() {
    log "re-initialising $IF (carrier was $(cat /sys/class/net/$IF/carrier 2>/dev/null))"
    stop_dhcp
    ip link set $IF down 2>/dev/null                    # first: see the note at the top
    [ -e $DRV/$DEV ] && echo $DEV > $DRV/unbind
    echo $DEV > $DRV/bind
    n=0; while [ ! -e /sys/class/net/$IF ] && [ $n -lt 20 ]; do sleep 1; n=$((n + 1)); done
    apply_mac                                           # the driver's mac_hwaddr= usually did it
    ip link set $IF up
    start_dhcp
    sleep 5
    log "$IF carrier now $(cat /sys/class/net/$IF/carrier 2>/dev/null), MAC $(cat /sys/class/net/$IF/address 2>/dev/null)"
}

keep_dns() {                                            # see eth-dns.sh
    d=$(cat /tmp/k1fix-eth-dns 2>/dev/null)
    [ -n "$d" ] || return 0
    grep -q "# eth0\$" /usr/data/resolv.conf 2>/dev/null && return 0
    for i in $d; do echo "nameserver $i # eth0" >> /usr/data/resolv.conf; done
}

resets() {
    c=$(grep -c "Resetting MCU" "$KLIPPY_LOG" 2>/dev/null)
    echo "${c:-0}"
}

carrier() { cat /sys/class/net/$IF/carrier 2>/dev/null; }

watch() {
    seen=$(resets)
    had_link=                       # eth0 had a link since the last check: only then can
                                    # Klipper's MCU power cycle have taken it away
    log "watching Klipper's starts"
    while sleep 2; do
        keep_dns
        [ "$(carrier)" = 1 ] && had_link=1
        now=$(resets)
        [ "$now" = "$seen" ] && continue
        # Klipper started (or its log was rotated): wait until its MCU resets are over
        while sleep 20; do n2=$(resets); [ "$n2" = "$now" ] && break; now=$n2; done
        seen=$now
        if [ "$(carrier)" = 1 ]; then log "Klipper started; the link survived it"
        elif [ -n "$had_link" ]; then log "Klipper started; the link has gone"; reinit
        fi                          # no cable (or no eth0): nothing to bring back
        had_link=
    done
}

is_k1max() {
    m=$(creality_sn read creality_model_str 2>/dev/null | tr 'A-Z' 'a-z')
    [ "$m" = "cr-k1 max" ]
}

case "$1" in
    mac) fixed_mac ;;
    now) reinit ;;
    watch) watch ;;
    service)
        if ! is_k1max; then log "not a K1 Max (model '$(creality_sn read creality_model_str 2>/dev/null)'): no Ethernet service"; exit 0; fi
        setsid sh /k1fix/eth.sh watch </dev/null >/dev/null 2>&1 &
        ;;
    *) sed -n '2,8p' "$0"; exit 1 ;;
esac
