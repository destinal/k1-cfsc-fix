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
# printer's own MAC (About screen, `get_sn_mac.sh mac`, which Wi-Fi uses) with the locally
# administered bit set (first byte | 0x02; if that bit was already set, bit 0x04 is flipped
# instead), so it is fixed, differs from Wi-Fi's, and is nobody's factory address.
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

fixed_mac() {
    want=$(head -n 1 /usr/data/eth_macaddr.txt 2>/dev/null | tr 'A-F' 'a-f' | sed 's/[^0-9a-f]//g')
    if [ ${#want} -eq 12 ]; then
        echo "${want:0:2}:${want:2:2}:${want:4:2}:${want:6:2}:${want:8:2}:${want:10:2}"; return 0
    fi
    own=$(get_sn_mac.sh mac 2>/dev/null | tr 'A-F' 'a-f' | sed 's/[^0-9a-f]//g')
    [ ${#own} -eq 12 ] || return 1
    first=$(printf '%02x' $(( 0x${own:0:2} | 2 )))
    [ "$first" = "${own:0:2}" ] && first=$(printf '%02x' $(( 0x$first ^ 4 )))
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

watch() {
    seen=$(resets)
    log "watching Klipper's starts (MAC $(cat /sys/class/net/$IF/address 2>/dev/null))"
    while sleep 2; do
        keep_dns
        now=$(resets)
        [ "$now" = "$seen" ] && continue
        # Klipper started (or its log was rotated): wait until its MCU resets are over
        log "Klipper's start-up MCU reset seen"
        while sleep 20; do n2=$(resets); [ "$n2" = "$now" ] && break; now=$n2; done
        seen=$now
        if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null)" = 1 ]; then log "link survived it"; else reinit; fi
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
