#!/bin/sh
# k1-cfsc-fix: give the printer eth0's DNS servers. Installed at boot as a hook of Creality's
# Ethernet DHCP script (/usr/apps/usr/bin/udhcpc_eth.sh.d/, in the /usr/deplibs overlay), which
# runs it as "$hook bound|renew|deconfig|..." with udhcpc's variables ($interface, $dns).
#
# Why: on the CFS-C line /etc/resolv.conf is a link to /usr/data/resolv.conf, but
# udhcpc_eth.sh writes eth0's nameservers to /home/creality/resolv.conf, which nothing reads,
# and the Wi-Fi side's DHCP script deletes /usr/data/resolv.conf every time it runs (also while
# no Wi-Fi is joined). A printer on Ethernet alone had no DNS (so no NTP time and no cloud).
# This writes eth0's lines, tagged "# eth0" as Creality's own scripts tag theirs, into
# /usr/data/resolv.conf and keeps the servers in /tmp/k1fix-eth-dns; the Ethernet service
# (eth.sh) puts the lines back whenever the Wi-Fi side has removed them.
# SPDX-License-Identifier: GPL-2.0-only
RC=/usr/data/resolv.conf
[ "$interface" = eth0 ] || exit 0
case "$1" in
    bound|renew)
        t=$(mktemp) || exit 0
        grep -v "# eth0\$" $RC 2>/dev/null > $t
        echo "$dns" > /tmp/k1fix-eth-dns
        for i in $dns; do echo "nameserver $i # eth0" >> $t; done
        cat $t > $RC
        rm -f $t
        # ntpd (started before eth0 had DNS) may have given up on its server names: with the
        # clock still unset, start it again now that names resolve (-g lets it step the clock)
        if [ "$(date +%Y)" -lt 2025 ] && [ -x /etc/appetc/init.d/S49ntp ]; then
            (sleep 2; /etc/appetc/init.d/S49ntp restart) </dev/null >/dev/null 2>&1 &
        fi
        ;;
    deconfig)
        rm -f /tmp/k1fix-eth-dns
        t=$(mktemp) || exit 0
        grep -v "# eth0\$" $RC 2>/dev/null > $t
        cat $t > $RC
        rm -f $t
        ;;
esac
exit 0
