# k1-cfsc-fix

Fixes for Creality K1-family printers (K1, K1 Max, K1C before 2025, K1 SE: the X2000E mainboard)
on Creality's **CFS-C firmware line** (V1.1.0.27, builds 20260428 and 20260703).

What's here now:

- `workaround/k1max-eth-fix.sh`: brings a K1 Max's Ethernet back after it dies shortly after boot,
  and gives `eth0` a fixed MAC address. It runs by hand, or from a PC after each boot.
- **In progress:** a reboot-proof installer that does the same thing by itself at every boot. It
  isn't published until it has been proven in the emulator.

## The bug

On the CFS-C firmware, a K1 Max loses Ethernet about 25 seconds after every boot. The switch still
shows link, but no traffic passes. `ip link set eth0 down/up` and `ethtool -r` don't bring it back.
Unbinding and rebinding the driver does.

- **What triggers it (certain).** Klipper is started with `--check-fw`. Before Klipper connects to
  its MCUs, Creality's `check_fw.py` power-cycles the MCU supply pins PB28 and PA07 for one second.
  It does this at every Klipper start, even when the MCU firmware is current. The older 1.3.x
  firmware only did this while reflashing the MCUs, with Klipper stopped.
- **Why the link stays dead (likely, not proven on hardware).** That supply probably also feeds the
  Ethernet PHY (a Realtek RTL8201F) or its adapter board. The PHY powers back up with its reset
  line already released, keeps link on the wire, and stops answering the SoC. Only a PHY reset pulse
  brings it back, and the driver's probe does one, which is why a rebind works.
- **Updating doesn't help.** The Ethernet driver, its settings, the device tree and `check_fw.py`
  are identical in 20260428 and 20260703.
- **The random MAC.** The Ethernet driver only takes a fixed MAC as a load parameter
  (`mac_hwaddr=`), and Creality's loader script never passes one. Without it, `eth0` gets a new
  random MAC at every boot, so DHCP reservations don't stick. The MAC on the About screen is not
  used by anything on this firmware: Wi-Fi uses a random `d0:31:10:...` address the firmware saved
  in `/usr/data/macaddr.txt`. On the 1.3.x firmware, Wi-Fi used the About MAC.
- **Never unbind while eth0 is up.** The driver frees its MDIO bus before it closes the interface.
  Unbinding while `eth0` is up uses freed memory: the kernel can oops, and every `ip` command then
  hangs. The script always takes `eth0` down first.

## The workaround, now

Copy `workaround/k1max-eth-fix.sh` to `/usr/data/k1max-eth-fix.sh` on the printer. `/usr/data`
survives reboots; most other places on this firmware don't. Then, as root on the printer (over SSH
on Wi-Fi):

```sh
sh /usr/data/k1max-eth-fix.sh now                                 # bring Ethernet back once
nohup sh /usr/data/k1max-eth-fix.sh watch >/dev/null 2>&1 &       # ...and after every Klipper start, until reboot
sh /usr/data/k1max-eth-fix.sh mac                                 # only give eth0 its fixed MAC
```

- **`now`:**
  1. Stops Creality's Ethernet monitor and DHCP client.
  2. Takes `eth0` down, then unbinds and rebinds the driver (this resets the PHY).
  3. Sets the fixed MAC.
  4. Brings `eth0` up and starts Creality's monitor again, which starts DHCP.
- **`watch`:** does `now` at once if the link is down (otherwise it only sets the MAC). It then
  watches `klippy.log`. After each Klipper start, once the MCU resets are over, it re-initialises
  Ethernet if the link has gone.
- **Log:** `/usr/data/printer_data/logs/eth-fix.log`.

### The fixed MAC

- If `/usr/data/eth_macaddr.txt` exists, its first line is used: 12 hex digits, colons allowed.
- Otherwise the script uses **the printer's own MAC**, the About screen's (`get_sn_mac.sh mac`),
  unchanged. On this firmware Wi-Fi doesn't use it (see above). On 1.3.x Wi-Fi did, so it is
  probably the address your router already knows for the printer. It never changes; reserve it in
  your router's DHCP settings.
- Only if Wi-Fi uses it after all does eth0 get its "locally administered" variant instead: the
  first byte FC becomes FE (if that bit is already set, another bit is flipped). "After all" means
  wlan0's MAC or `/usr/data/macaddr.txt` is the same, for example because you put it there
  yourself.

### Starting `watch` after each boot

I couldn't find a supported way on this firmware to run a user script at boot. The root file system
is rebuilt from the kernel image at every start, and only `/usr/data` persists. Until the installer
is ready, start `watch` after each boot from another machine (a PC, NAS or Home Assistant), over
Wi-Fi:

```sh
ssh root@<printer-wifi-ip> 'nohup sh /usr/data/k1max-eth-fix.sh watch >/dev/null 2>&1 &'
```

The printer's SSH host key may change at every boot (dropbear keeps its keys in RAM), so tell your
SSH client not to pin it.

## What was tested, and where

All tests ran in an **emulator**,
[scribbler](https://github.com/destinal/scribbler). **Nothing here has been run on a real printer
yet.** The emulated K1 Max:

- runs Creality's unmodified CFS-C firmware (20260703, and 20260428 for the earlier tests);
- models the RTL8201F PHY;
- reproduces the failure as a what-if: the PHY is wired to PB28 so that `check_fw.py`'s power cycle
  wedges it.

Its identity MAC was set to a made-up `FC:...` address, so the locally administered change shows.

SEEN on 20260703 with the fault on (the version before two small fixes to `watch`, see below):

- At boot: link up at about 15 s, then down at about 31 s, right after Klipper's MCU reset.
- **`now`:** link up again within 3 s. `eth0` got the fixed MAC (`fe:...`) and a DHCP lease on it.
- **`watch`:** Klipper was restarted and its MCU reset killed the link. `watch` noticed, waited for
  the resets to end, re-initialised, and the link came back with the same MAC and the same lease.
- **Power cycle:** the script survived it in `/usr/data`. `watch` started after boot found the
  link dead, re-initialised it, and got the fixed MAC and the same lease as before the power cycle.
- **`eth_macaddr.txt`:** an address in it wins, and `mac` sets it. Removing the file and running
  `mac` again restores the default fixed MAC.
- **The MAC rule:** these runs used the earlier rule, which always took the locally administered
  variant (`fe:...`). The current rule was SEEN on 20260703, with Wi-Fi's `macaddr.txt` holding
  `d0:31:10:...`:
  - `mac` gave eth0 the About MAC unchanged (`fc:...`);
  - with that MAC written into `macaddr.txt`, it gave the variant (`fe:...`);
  - with `macaddr.txt` put back, it was `fc:...` again, with the link up.

SEEN with the current version, on 20260428 with the fault on:
- `watch`, started with the link already dead, re-initialised at once and set the fixed MAC
  (`fe:...`).
- A Klipper restart killed the link again; `watch` brought it back by itself, with the same MAC
  and the same DHCP lease.

The two fixes: `watch` no longer re-initialises when only restarting Creality's monitor returned
an error, and it counts Klipper's MCU resets right when `klippy.log` has none yet.

An earlier version set the MAC after rebinding while Creality's monitor had already brought `eth0`
up again. The kernel refused that (`Device or resource busy`) and the MAC stayed random. The current
version stops the monitor first and checks that the MAC really changed.

## Coming: the reboot-proof installer

The installer will be a one-liner that:

- adds a small boot hook to the printer's own kernel image (rebuilt on the printer, in the inactive
  A/B slot);
- mounts a persistent overlay on `/overlay`, laid out as on the 1.3.x firmware;
- loads the Ethernet driver with the fixed MAC from the first second;
- runs this re-init after Klipper's MCU check.

It isn't published until it has been proven in the emulator, including recovery from a bad kernel.

## License

GPL-2.0 (see `LICENSE`).
