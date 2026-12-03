# k1-cfsc-fix, boot stage 2: sourced by /bin/seed.sh right after it mounts the firmware's
# squashfs on /usr/deplibs, before it starts the services in /etc/appetc/init.d (S11 loads the
# drivers). /usr/data is mounted by then.
#   1. overlayfs on /usr/deplibs (where /usr/apps, /usr/bin, /usr/lib, /usr/share and
#      /etc/appetc point): upper /overlay/deplibs/upper, work /overlay/deplibs/work. (Not
#      under /overlay/upper: an upper directory inside another overlay's upper directory is
#      "undefined behaviour" to the kernel, which says so.)
#   2. the Ethernet driver's loader script, with mac_hwaddr= added (generated at every boot
#      from the firmware's own soc_mac_driver.sh), so eth0 has its fixed MAC from the start
#   3. the Ethernet service and the boot-success report, in the background
# Sourced into seed.sh's shell: only k1fix_* names, no exit.
# SPDX-License-Identifier: GPL-2.0-only

k1fix_say() { echo "k1-cfsc-fix: $*" > /dev/console 2>/dev/null; echo "k1-cfsc-fix: $*" > /dev/kmsg 2>/dev/null; }

k1fix_after_deplibs() {
    k1fix_mark=/overlay/k1fix/last-boot
    if ! grep -q '^overlay / overlay ' /proc/mounts; then
        k1fix_say "no overlay on / (see the kernel log); stage 2 skipped"
        return 0
    fi
    k1fix_drv=/usr/deplibs/apps/module_driver/soc_mac_driver.sh
    k1fix_gen=/overlay/deplibs/upper/apps/module_driver/soc_mac_driver.sh
    k1fix_orig=/tmp/k1fix-soc_mac_driver.sh
    rm -f $k1fix_orig
    # the firmware's own file, from the squashfs (before the overlay hides it)
    grep -q '^/dev/mmcblk0p[78] /usr/deplibs squashfs ' /proc/mounts && [ -f $k1fix_drv ] && cp $k1fix_drv $k1fix_orig
    # a file we generated at an earlier boot goes; it is made again below from this firmware's
    if [ -f $k1fix_gen ] && grep -q '^# k1-cfsc-fix: generated' $k1fix_gen; then rm -f $k1fix_gen; fi

    mkdir -p /overlay/deplibs/upper /overlay/deplibs/work
    if mount -t overlay overlay -o lowerdir=/usr/deplibs,upperdir=/overlay/deplibs/upper,workdir=/overlay/deplibs/work /usr/deplibs; then
        echo "deplibs overlay ok" >> $k1fix_mark
    else
        k1fix_say "the overlay on /usr/deplibs did not mount"
        echo "deplibs overlay FAILED" >> $k1fix_mark
    fi

    k1fix_mac=$(sh /k1fix/eth.sh mac 2>/dev/null)
    if [ -n "$k1fix_mac" ] && [ -f $k1fix_orig ] && [ "$(grep -c '^insmod soc_mac_driver.ko ' $k1fix_orig)" = 1 ] &&
       ! grep -q 'mac_hwaddr' $k1fix_orig && [ ! -e $k1fix_gen ]; then
        mkdir -p /usr/deplibs/apps/module_driver
        { echo "# k1-cfsc-fix: generated at boot from the firmware's own soc_mac_driver.sh, with mac_hwaddr= added"
          sed "s/^insmod soc_mac_driver.ko /insmod soc_mac_driver.ko mac_hwaddr=$k1fix_mac /" $k1fix_orig
        } > $k1fix_drv.k1fix && mv $k1fix_drv.k1fix $k1fix_drv
        echo "eth0 MAC $k1fix_mac" >> $k1fix_mark
    else
        echo "eth0 MAC not set at load (mac '$k1fix_mac')" >> $k1fix_mark
    fi
    rm -f $k1fix_orig

    # eth0's DNS servers into /usr/data/resolv.conf (see eth-dns.sh), as a hook of Creality's
    # Ethernet DHCP script, which runs "$0.d/*"
    if grep -q '^overlay /usr/deplibs overlay ' /proc/mounts; then
        mkdir -p /usr/deplibs/apps/usr/bin/udhcpc_eth.sh.d &&
            ln -sf /k1fix/eth-dns.sh /usr/deplibs/apps/usr/bin/udhcpc_eth.sh.d/50-k1fix-dns
    fi

    sh /k1fix/eth.sh service
    sh /k1fix/confirm.sh start
    return 0
}
k1fix_after_deplibs
