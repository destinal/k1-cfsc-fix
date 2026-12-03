#!/bin/sh
# K1 Max on Creality's CFS-C firmware (V1.1.0.27.20260428 / 20260703): bring Ethernet back after
# Klipper's start-up MCU power cycle (check_fw.py drops PB28/PA07 for a second at every Klipper
# start), and give eth0 a fixed MAC address.  Run as root.  Keep it in /usr/data (it survives).
#
#   sh /usr/data/k1max-eth-fix.sh now     re-initialise Ethernet once, now
#   sh /usr/data/k1max-eth-fix.sh watch   do it now if the link is down, then again after every
#                                         Klipper start (watching klippy.log); runs until reboot
#   sh /usr/data/k1max-eth-fix.sh mac     only give eth0 its fixed MAC (link goes down and up)
#
# The MAC: the one in /usr/data/eth_macaddr.txt if you put one there (12 hex digits, colons
# allowed, like /usr/data/macaddr.txt); otherwise the printer's own MAC - the About screen's, which
# Wi-Fi uses - with the "locally administered" bit set (first byte FC -> FE): fixed, different from
# Wi-Fi's, and never another device's factory address.
#
# Never unbind the driver while eth0 is up: its remove path frees the MDIO bus before it closes
# the interface (a crash that leaves every `ip` command hanging). This script takes eth0 down first.

export PATH="/bin:/sbin:/usr/bin:/usr/sbin:/usr/apps/bin:/usr/apps/sbin:/usr/apps/usr/bin:/usr/apps/usr/sbin"
export LD_LIBRARY_PATH="/lib:/lib32:/usr/lib:/usr/lib32:/usr/apps/lib:/usr/apps/lib32:/usr/apps/usr/lib:/usr/apps/usr/lib32"
IF=eth0
DEV=stmmaceth.0
DRV=/sys/bus/platform/drivers/stmmaceth
LOG=/usr/data/printer_data/logs/eth-fix.log
KLIPPY_LOG=/usr/data/printer_data/logs/klippy.log

log() { echo "$(date '+%F %T') $*" >> "$LOG"; echo "$*"; }

fixed_mac() {
    want=$(head -n 1 /usr/data/eth_macaddr.txt 2>/dev/null | tr 'A-F' 'a-f' | sed 's/[^0-9a-f]//g')
    if [ ${#want} -eq 12 ]; then
        echo "${want:0:2}:${want:2:2}:${want:4:2}:${want:6:2}:${want:8:2}:${want:10:2}"; return
    fi
    own=$(get_sn_mac.sh mac 2>/dev/null | tr 'A-F' 'a-f' | sed 's/[^0-9a-f]//g')
    [ ${#own} -eq 12 ] || return 1
    first=$(printf '%02x' $(( 0x${own:0:2} | 2 )))
    # already locally administered (so the same as Wi-Fi's): flip another bit to stay different
    [ "$first" = "${own:0:2}" ] && first=$(printf '%02x' $(( 0x$first ^ 4 )))
    echo "$first:${own:2:2}:${own:4:2}:${own:6:2}:${own:8:2}:${own:10:2}"
}

stop_dhcp() {
    # Creality's eth monitor (ip monitor + udhcpc): it brings a new eth0 up at once, before its MAC
    # can be set, and after a rebind it follows the old interface
    /etc/appetc/init.d/S55eth_monitor stop >/dev/null 2>&1
    for p in $(ps | grep "udhcpc -i $IF" | grep -v grep | awk '{print $1}'); do kill "$p"; done
}

start_dhcp() {
    /etc/appetc/init.d/S55eth_monitor start >/dev/null 2>&1
}

apply_mac() {                                           # with eth0 down and nothing to bring it up
    mac=$(fixed_mac) || { log "no MAC found in the sn_mac partition; MAC left as it is"; return; }
    ip link set $IF down
    ip link set $IF address "$mac"
    if [ "$(cat /sys/class/net/$IF/address 2>/dev/null)" = "$mac" ]; then log "$IF MAC set to $mac"
    else log "could not set $IF's MAC to $mac (it is $(cat /sys/class/net/$IF/address 2>/dev/null))"; fi
}

set_mac() {
    mac=$(fixed_mac) || { log "no MAC found in the sn_mac partition; MAC left as it is"; return; }
    [ "$(cat /sys/class/net/$IF/address 2>/dev/null)" = "$mac" ] && return
    stop_dhcp                                           # udhcpc keeps the MAC it started with
    apply_mac
    ip link set $IF up
    start_dhcp
}

reinit() {
    log "re-initialising $IF (carrier was $(cat /sys/class/net/$IF/carrier 2>/dev/null))"
    stop_dhcp
    ip link set $IF down 2>/dev/null                    # first: see the note at the top
    [ -e $DRV/$DEV ] && echo $DEV > $DRV/unbind
    echo $DEV > $DRV/bind
    n=0; while [ ! -e /sys/class/net/$IF ] && [ $n -lt 20 ]; do sleep 1; n=$((n + 1)); done
    apply_mac
    ip link set $IF up
    start_dhcp
    sleep 5
    log "$IF carrier now $(cat /sys/class/net/$IF/carrier 2>/dev/null), $(dmesg | grep -o 'PHY ID [0-9a-f]* at [0-9]*' | tail -1)"
}

resets() { c=$(grep -c "Resetting MCU" "$KLIPPY_LOG" 2>/dev/null); echo "${c:-0}"; }   # grep -c prints 0 and fails when nothing matches

case "$1" in
    now) reinit ;;
    mac) set_mac ;;
    watch)
        if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null)" = 1 ]; then set_mac; else reinit; fi
        seen=$(resets)
        while sleep 2; do
            now=$(resets)
            [ "$now" = "$seen" ] && continue
            # Klipper started again (or rotated its log): wait until its MCU resets are over
            log "Klipper's start-up MCU reset seen in klippy.log"
            while sleep 20; do n2=$(resets); [ "$n2" = "$now" ] && break; now=$n2; done
            seen=$now
            if [ "$(cat /sys/class/net/$IF/carrier 2>/dev/null)" = 1 ]; then log "link survived it"; else reinit; fi
        done
        ;;
    *) sed -n '2,13p' "$0"; exit 1 ;;
esac
