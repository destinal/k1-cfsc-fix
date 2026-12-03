# k1-cfsc-fix

A reboot-proof fix for Creality K1-family printers (X2000E mainboard: K1, K1 Max, K1C before
2025, K1 SE) on Creality's **CFS-C firmware line**, V1.1.0.27.20260428 and .20260703.

- **The fix:** a small boot hook built into your printer's own kernel image, on the printer
  itself. It gives the printer:
  - **a persistent overlay**, laid out as on the 1.3.x firmware. Files under `/etc`, `/usr/apps`,
    `/usr/share` and so on survive reboots, and `S??` services in `/overlay/upper/etc/init.d`
    start at boot.
  - **the K1 Max's Ethernet fix:** a fixed MAC from the first second; Ethernet brought back
    after Klipper's start-up MCU power cycle kills it; and DNS on Ethernet.
- **Also here:** `workaround/k1max-eth-fix.sh`, the earlier stop-gap that you start by hand after
  each boot.

**State: tested only in an emulator** ([scribbler](https://github.com/destinal/scribbler)), not
yet on a real printer. Read "Risks" before you install.

## Install

**Requirements:**
- A K1-family printer on V1.1.0.27.20260428 or .20260703 (CFS-C firmware). The installer checks
  this and refuses anything else, having changed nothing.
- Root SSH access.
- **Wi-Fi joined.** If your printer normally uses Ethernet only, join Wi-Fi once to install. On
  this firmware, Ethernet dies about 25 s after boot, and has no DNS even while it works. After
  the install, both work with Wi-Fi off.
- About 110 MiB of free memory (normally there is about 125). If it says there isn't enough, stop
  Klipper first: `/etc/appetc/init.d/CS55klipper_service stop`.
- **Recommended:** [nocry](https://github.com/destinal/nocry)'s boot loader and rescue system
  (README: "Rescue system on the printer"). Install it first, so a new kernel that does not start
  is undone by itself (see "Safety").

Then, over SSH:

```sh
wget -qO- https://raw.githubusercontent.com/destinal/k1-cfsc-fix/main/install.sh | sh
```

`wget` here is busybox's, which does not verify the server's certificate. If you want the
installer itself fetched over verified HTTPS too, use the printer's Python:

```sh
python3 -c "import urllib.request as u; open('/tmp/i.sh','wb').write(u.urlopen('https://raw.githubusercontent.com/destinal/k1-cfsc-fix/main/install.sh').read())" && sh /tmp/i.sh
```

Note that `curl` on this firmware is not curl: `/usr/apps/usr/bin/curl` is a small example
program of the libhv library and does not understand curl's options.

It says what it will do and asks first (`-y` skips the question). Then switch the printer off and
on.

```sh
sh install.sh status       # what is installed, and whether the hook ran at this boot
sh install.sh uninstall    # back to the original slot (add --clear-overlay to empty the overlay)
sh install.sh check        # only the checks
```

(With the one-liner: `wget -qO- .../install.sh | sh -s status`, or `... | sh -s uninstall`. The
installer fetches its files from the `main` branch; `--ref BRANCH` or `K1FIX_REF=BRANCH` chooses
another branch or tag, together with that branch's `install.sh`.)

### What the installer does

1. **Checks.**
   - The partitions are the K1 family's layout; the board is an X2000E.
   - The identity record names a K1-family mainboard (`CR4CU220812S10/S11/S12`) and model.
   - `/etc/version` is V1.1.0.27.
   - The kernel in one slot is byte for byte one of the two tested builds. If the other slot
     already holds our kernel, that counts as well.
   - The tools it needs are there, and there is enough memory and space.
2. **Downloads** its files with Python, over HTTPS verified against the printer's CA
   certificates. It checks each file's SHA-256 against the list inside `install.sh`. If the
   clock is wrong (no network time yet), it sets the clock first from the HTTP `Date` header.
   It never falls back to an unverified download.
3. **rootfs_data** (`mmcblk0p9`, 100 MiB) is unused on this firmware line. It becomes the overlay.
   - **First install only:** it may still hold the 1.3.x firmware's overlay with your old mods,
     which would not fit the new firmware. They are saved to
     `/usr/data/k1-cfsc-fix/rootfs_data-before-k1-cfsc-fix-<date>.tar.gz`, then the partition is
     formatted. nocry's start reporter (`upper/etc/init.d/S98nocryboot`), if present, is kept.
   - **Later runs** never clear it again: there is a marker in `/usr/data/k1-cfsc-fix/` and one
     on the partition.
4. **Rebuilds your own kernel image** with the boot hook in its initramfs, on the printer
   (`payload/kimage.py`, plus a static `xz`). It then checks the result by unpacking it again.
   Nothing of Creality's is downloaded; your kernel is read from your printer.
5. **Prepares the other A/B slot.**
   - It is made a complete copy of the running one, where it differs: the boot logo image and
     the system image.
   - Then the rebuilt kernel goes in.
   - Every write is read back. **The running (original) slot is not touched.**
6. **Switches slots** the way Creality's updater does: the `ota` record in `mmcblk0p1`. With
   nocryboot, the new slot goes on trial for 3 starts.

### What the boot hook does at every start

1. **`/linuxrc` in the initramfs** (the kernel starts it as the first process):
   - mounts rootfs_data on `/overlay`;
   - loads `overlay.ko` from it;
   - puts an overlayfs over the initramfs root (upper `/overlay/upper`, work `/overlay/work`, as
     on 1.3.x), so `/etc/init.d/S??` scripts kept there run;
   - starts init.

   If anything is missing or fails, it starts init exactly as the stock firmware does, without
   the overlay.
2. **`seed.sh`** (one line added), right after it mounts the firmware's squashfs on
   `/usr/deplibs`:
   - **an overlayfs on `/usr/deplibs`.** `/usr/apps`, `/usr/bin`, `/usr/lib`, `/usr/share` and
     `/etc/appetc` all point there. Upper `/overlay/deplibs/upper`, work
     `/overlay/deplibs/work`. It is not under `/overlay/upper`: the kernel calls nested upper
     directories undefined behaviour.
   - **The Ethernet driver's loader script, with `mac_hwaddr=` added.** It is generated from the
     firmware's own `soc_mac_driver.sh` at every boot, so `eth0` never has a random MAC.
   - **A DHCP hook for eth0's DNS servers**, and the Ethernet service.
   - **The start report for nocryboot.**

Where your changes go: files you change under `/etc`, `/bin` and so on land in
`/overlay/upper/...`. Files under `/usr/apps`, `/usr/share`, `/usr/bin` and so on land in
`/overlay/deplibs/upper/...`. On this firmware those paths are links into `/usr/deplibs`, so
`/usr/share/klipper/x` is `/overlay/deplibs/upper/share/klipper/x`. `S??` scripts in
`/overlay/upper/etc/init.d` run early, from rcS, before `/usr/data` is mounted. Creality's own
services are in `/etc/appetc/init.d`, and an `S??` you add there (it lands in
`/overlay/deplibs/upper/apps/etc/init.d`) runs with them, after everything is mounted. To switch
the hook off without uninstalling, create `/overlay/k1fix/disabled`.

### The Ethernet part (K1 Max)

- **Fixed MAC.**
  - `/usr/data/eth_macaddr.txt` if it exists (12 hex digits).
  - Otherwise **the printer's own MAC**, the one on the About screen, unchanged. On the CFS-C
    firmware Wi-Fi does not use it: Wi-Fi takes `/usr/data/macaddr.txt`, a random `d0:31:10:...`
    address the firmware made up and saved. On the 1.3.x firmware Wi-Fi did use it, so this is
    probably the address your router already knows for the printer.
  - Only if Wi-Fi uses it after all (wlan0's MAC or `macaddr.txt` is the same, e.g. because you
    put it there yourself), eth0 gets its locally administered variant instead: first byte FC
    becomes FE.

  The MAC never changes, so reserve it in your router.
- **After every Klipper start:** once Klipper's MCU power cycle is over, if the link has gone, the
  service re-initialises Ethernet:
  1. stops Creality's Ethernet monitor;
  2. takes `eth0` down (never unbind while it is up: the driver then uses freed memory);
  3. unbinds and binds the driver, which resets the PHY;
  4. starts the monitor again, which starts DHCP.
- **DNS on Ethernet.** Creality's Ethernet DHCP script writes the nameservers to
  `/home/creality/resolv.conf`, which nothing reads, and the Wi-Fi side keeps deleting
  `/usr/data/resolv.conf`. So on Ethernet alone the printer had no DNS: no network time, no
  cloud. The hook keeps eth0's servers in `/usr/data/resolv.conf`.
- **Log:** `/usr/data/k1-cfsc-fix/eth.log`.

## Safety

- **With nocryboot** (nocry's boot loader with its start counter): the new slot starts on trial.
  The hook reports success 45 s after a start, with the overlay up, using nocry's own protocol (it
  erases the second sector of `ota` and adds a line to `/usr/data/nocryboot-confirm.log`). If the
  report never comes, nocryboot goes back to the original slot after 3 starts. A kernel that
  panics restarts by itself after 10 s, so that happens with nobody touching the printer. In the
  emulator, a deliberately broken kernel was back on the original slot within about 40 s.
- **Without nocryboot** (Creality's loader): the installer warns and asks before it switches.
  Creality's loader has no way back from a slot that does not start: a broken kernel would restart
  for ever. The installer guards against that:
  - it verifies the rebuilt image completely before writing it (CRCs, sizes, unpacked again);
  - it reads back every write;
  - it leaves the original slot as it was.

### Recovery

- **The printer does not come back after the install:**
  - *With nocryboot:* switch it off and on. Within 3 starts it is back on the original slot.
    `sh install.sh status` then shows the note `nocryboot:failed=...`.
  - *Without nocryboot:* hold the BOOT button on the mainboard while switching on (USB boot mode),
    connect the printer to a computer by USB, and run `nocry slots --set a` (or `b`: the slot the
    installer called "original") with [nocry](https://github.com/destinal/nocry). The original
    slot was not changed.
- **It starts, but you want the hook gone:** `sh install.sh uninstall`, then power cycle.
- **After a Creality firmware update:** the update writes the other slot (the original one) and
  switches to it. The printer then runs plain stock firmware; nothing breaks, but the fix is off.
  Run the one-liner again. If the update brought a version this installer was not tested with, it
  says so and changes nothing.

## What was tested, and where

Everything was tested in the scribbler emulator (an emulated K1 Max on Creality's unmodified
firmware, with a model of its RTL8201F Ethernet PHY). **Nothing has been run on a real printer
yet.**

- **The fault.** The emulated board was wired so that `check_fw.py`'s PB28 power cycle wedges the
  PHY. This is a what-if: on the real board it is the likely cause, not a proven one.
- **The identity MAC** was set to a made-up `FC:...` address. The runs listed below used the
  earlier MAC rule (always the locally administered variant, `fe:...`). The current rule (the
  About MAC unchanged, `fc:...`, unless Wi-Fi uses it) was checked with the workaround script on
  the printer and with all its cases under bash.
- **No speed-ups:** no heating or printing was involved.

On **V1.1.0.27.20260703**, with nocryboot 0.6 and Wi-Fi not joined (Ethernet only):

- **Refusal:** a wrong printer model was refused, with every partition byte-identical afterwards.
- **First install:** an old 1.3.x-style overlay in rootfs_data was saved (`.tar.gz`) and
  cleared. The other slot was filled, the kernel rebuilt and written, and the slot armed for
  trial (about 20 s).
- **The hooked boot:**
  - nocryboot started the rebuilt kernel. The hook mounted the overlay on `/` and on
    `/usr/deplibs`, and the old 1.3.x mod no longer ran.
  - The hook reported success after 45 s, and nocryboot's note was erased.
  - An `S90` test service in `/overlay/upper/etc/init.d` ran.
  - Files written to `/etc` and `/usr/apps` survived power cycles and a second install run. The
    second run did not clear the overlay; it re-armed the trial.
- **Ethernet and DNS:**
  - eth0 had the fixed MAC from driver load, and **the first DHCP Discover carried it** (tcpdump
    at boot: client hardware address and client-id `fe:...`). wlan0's MAC differs.
  - The fault wedged the PHY at Klipper's start, and the service brought the link back by itself
    with the same DHCP lease.
  - With Wi-Fi not joined, DNS worked and network time was set.
- **Fallback:** a deliberately broken kernel (its `/linuxrc` exits, so the kernel panics) on
  trial: three automatic restarts, then nocryboot started the original slot by itself
  (`nocryboot:failed=B`). Installing again from there worked.
- **nocry's own reporter:** `S98nocryboot` placed in `/overlay/upper/etc/init.d` also ran and
  reported success with the overlay up.
- **A Creality update afterwards:** the 20260703 package was put through the firmware's own
  update path (`/usr/data/upgrade/state`, `upgbox`, at boot, from the fixed slot). It wrote the
  original slot and switched to it; the printer came up on plain stock firmware, with nothing
  broken. Running the installer again put the fix back.
- **Uninstall:** back on the original slot, both kernels stock again, no trace of the hook at the
  next boot. The overlay's contents and the backup were kept.

On **V1.1.0.27.20260428**, with Creality's boot loader (no nocryboot):

- **Refusal:** with the untested build 20251225 in the slot, the installer refused, and every
  partition was byte-identical afterwards.
- **Install:** the warning about the missing safety net, the backup and clearing of an old 1.3.x
  overlay, the copy of slot A into slot B, and the rebuilt kernel.
- **Boot:** Creality's own loader started the rebuilt kernel, the hook ran (overlay on `/` and on
  `/usr/deplibs`), and the old 1.3.x mod was gone.
- **Ethernet:** fixed MAC `fe:...` (wlan0's differs). The fault wedged the PHY at Klipper's start
  and the service brought it back by itself, with the same lease. DNS and network time worked
  with Wi-Fi not joined.
- **Uninstall** (run from the fixed slot): the next boot was the original slot, without the hook.

**The real one-liner from GitHub** (installer branch, `--ref installer`), on fresh 20260703
printers with nocryboot:
- **Over Ethernet** (DNS added by hand for that run, clock set back to 2000): the installer set the
  clock from the HTTP `Date` header, downloaded and checked its 8 files over verified HTTPS, and
  installed. After a power cycle: hook, trial report, fixed MAC, recovery from the fault.
- **Over Wi-Fi, as most owners will run it** (first run: Wi-Fi only, no Ethernet).
  - Joined to Wi-Fi, the one-liner installed: an old 1.3.x overlay was saved and cleared, and the
    8 files were downloaded and checked.
  - After a power cycle: the hook ran with both overlays, the trial report erased nocryboot's note,
    and Wi-Fi came back by itself. Wi-Fi's MAC was the firmware's random `d0:31:10:...` one, and
    the Ethernet driver got the About MAC unchanged (`fc:...`).
- **Ethernet with the fault and Wi-Fi joined, both at once** (the reported setup; the `main`
  one-liners exactly as written here and in nocry's README, over Wi-Fi):
  - Before the fix: Ethernet came up, the fault killed it at Klipper's start, Wi-Fi stayed up.
  - nocry's one-liner installed nocryboot and the rescue system; this one-liner then installed.
  - After a power cycle: the hook ran and reported success; eth0 had the About MAC and wlan0 kept
    its own; the fault took eth0 down and the watcher brought it back while Wi-Fi stayed up; both
    interfaces had addresses and DNS. The same again after a Klipper restart.
- **The current MAC rule and watcher:**
  - The same printer, switched to Ethernet with the fault: eth0 had the About MAC, and the fault
    after a Klipper restart was repaired by itself.
  - With no Ethernet at all, Klipper restarts no longer cause a pointless re-initialisation: the
    watcher acts only if eth0 had a link before Klipper's MCU reset.

Not exercised in these runs: keeping nocry's `S98nocryboot` across the first clear (none was
there). The earlier test installs above read their files from a local folder on the printer
(`K1FIX_BASE=/folder`), with the same SHA-256 checks; the GitHub runs used the real download
path.

## Risks

- **Not tried on real hardware.** The emulator reproduces Creality's software exactly, and the
  board closely, but not every detail of the real eMMC, memory and timing.
- **overlay.ko** is built from mainline Linux 5.10.186 with Creality's kernel configuration (read
  out of the kernel itself), not from Creality's own kernel tree, which is not published. Its
  version stamp matches and it worked in every test here, but a difference in Creality's tree in
  a structure overlayfs uses cannot be ruled out. See `build/overlay/`.
- **Without nocryboot,** a kernel that does not start means USB boot mode and a computer.
- **The overlay is shared by both slots.** Files in the overlay that come from an older firmware
  can hide newer ones after an update and a reinstall, as on 1.3.x.

## Building the binaries

- `build/overlay/build.sh`: overlay.ko from Linux 5.10.186 (kernel.org, SHA-256 checked) with the
  firmware's own configuration and two build-only patches. Reproduces the shipped file byte for
  byte.
- `build/xz/build.sh`: the static mipsel `xz` from XZ Utils 5.8.1 with zig. Reproduces the
  shipped file byte for byte.
- `tools/update-sums.sh`: writes the payload's SHA-256 list into `install.sh`.
- `docs/kernel-repack.md`: how the kernel image is rebuilt, layer by layer.

## The workaround (without installing)

`workaround/k1max-eth-fix.sh` does the Ethernet re-init and the fixed MAC by hand, and lasts
until the next boot. Copy it to `/usr/data/k1max-eth-fix.sh`, then:

```sh
sh /usr/data/k1max-eth-fix.sh now                               # bring Ethernet back once
nohup sh /usr/data/k1max-eth-fix.sh watch >/dev/null 2>&1 &     # ...and after every Klipper start
sh /usr/data/k1max-eth-fix.sh mac                               # only set eth0's fixed MAC
```

Start `watch` after each boot, for example from another machine:

```sh
ssh root@<printer-ip> 'nohup sh /usr/data/k1max-eth-fix.sh watch >/dev/null 2>&1 &'
```

It logs to `/usr/data/printer_data/logs/eth-fix.log`. It was tested in the same emulator: on
20260703 (`now`, `watch` through a Klipper restart and a power cycle, `eth_macaddr.txt`, the MAC
rule) and on 20260428 (`watch` from a dead link and through a Klipper restart, same MAC and
lease). The current MAC rule was checked with it on 20260703: the About MAC unchanged, the
variant when `macaddr.txt` holds the same MAC, and back again.

## The bug, briefly

- **What happens.** On the CFS-C firmware, Klipper is started with `--check-fw`. Creality's
  `check_fw.py` then power-cycles the MCU pins PB28/PA07 at every Klipper start. On a K1 Max the
  link dies at that moment. It stays dead until the PHY is reset, which a driver rebind does.
  `ip link down/up` and `ethtool -r` don't help.
- **Why it stays dead (likely, unproven).** The same supply probably feeds the PHY. It powers back
  up with its reset line already released and stops answering the SoC.
- **The MAC.** The driver only takes a fixed MAC as a load parameter, and Creality's script never
  passes one. Without it, eth0's MAC is random at every boot.
- **Updating doesn't help.** 20260428 and 20260703 are identical in all of this.

## License

GPL-2.0 (see `LICENSE`). overlay.ko is built from the Linux kernel's source.
