# tscsync

Fixes "TSC warp between CPUs" on AMD machines before Linux boots, so the
kernel keeps the fast TSC clocksource instead of falling back to HPET.

```
tsc: Marking TSC unstable due to check_tsc_sync_source failed
clocksource: Switched to clocksource hpet
```

If your kernel log shows those lines on every boot, your firmware (BIOS) is
handing over with the CPU cores' Time Stamp Counters out of sync. tscsync is a
small UEFI program that runs from the boot loader (GRUB, systemd-boot or rEFInd)
just before Linux, measures every
core's TSC, moves the lagging ones forward until they agree, and then checks
the result with a test modelled on the kernel's own.

On a Legion Pro 5 16ADR10 this turned a 5.2-billion-cycle warp (about 2 s) on
every boot into cores that agree to within about ±10 cycles, and Linux kept
the TSC on every cold boot and reboot. It also kept it after resume from deep
sleep (S3), but that is down to the firmware's resume path, not tscsync: see
[Sleep](#sleep).

## Do I need it?

Check the current boot:

```sh
journalctl -k -b | grep -iE 'TSC warp|TSC unstable'
cat /sys/devices/system/clocksource/clocksource0/current_clocksource
```

You are affected if the first command prints `Measured N cycles TSC warp
between CPUs` and the second prints `hpet`. tscsync is designed for:

- AMD Zen (families 17h, 19h, 1Ah) and Hygon (18h) CPUs. They have no
  `IA32_TSC_ADJUST`, so the kernel cannot repair the offset itself.
- Laptops and desktops of any brand whose firmware leaves the TSCs unsynced.
  Reported so far on Lenovo Legion and IdeaPad models; see
  [docs/HARDWARE.md](docs/HARDWARE.md).

You do **not** need it on Intel CPUs with `TSC_ADJUST` (the kernel fixes
those itself), and it cannot help if the warp is caused by something other
than the boot-time offset.

## Why bother

With HPET, every clock read goes to a slow timer chip (about 1.2 µs instead of
tens of nanoseconds). The kernel and desktop read the clock tens of thousands
of times a second, which costs latency and power. On the Legion, idle CPU
temperature dropped from 66–72 °C to 59–63 °C after the fix.

Forcing the TSC with `tsc=reliable` does not work: the cores really are out of
sync, which causes audio and video stutter. The out-of-tree `tsc=directsync`
kernel patch tries to fix it in the kernel but was rejected upstream. tscsync
fixes the offset before the kernel starts, so the kernel's own safety checks
stay on and confirm the result.

## How it works

1. GRUB runs `tscsync.efi` before showing its menu. systemd-boot and rEFInd
   load the same code as a driver before theirs
   (`EFI/systemd/drivers/tscsyncx64.efi`, or `drivers_x64/tscsyncx64.efi` in
   rEFInd's folder). If two loaders each start a copy in one boot (rEFInd
   chaining to systemd-boot), only the first one runs.
2. It asks every core for its TSC through the firmware's MP services and
   measures each core's offset against the boot processor (BSP).
3. In sync mode it moves counters **forward only**: the BSP catches up to the
   other cores if they are ahead, then every core still lagging catches up to
   the BSP. It repeats until each core is within about 10 cycles.
4. It verifies every core with a lock-and-compare test like the kernel's
   `check_tsc_warp()`, stores a report in RAM, and returns to the boot loader.
5. Linux boots, finds the TSCs in sync and keeps the TSC clocksource.

The whole run takes about 0.6 s. Details and measurements:
[docs/DESIGN.md](docs/DESIGN.md).

## Safety

- It never writes flash, NVRAM or firmware settings. The TSC registers it
  changes reset at power-off, and its report is a RAM-only EFI variable. Its
  only disk writes are its own hang-guard flag: in grubenv with GRUB, or small
  files in `EFI/tscsync/` on the EFI system partition with systemd-boot or
  rEFInd.
- `install.sh` starts in read-only measure mode. You switch to sync only after
  you've seen the numbers.
- Large corrections only move counters forward. Backward steps are capped at
  1 million cycles (about 0.4 ms) and only used for fine-tuning.
- If tscsync ever hangs, the next boot skips it and turns it off (the hang
  guard). If it ran fine but 3 boots in a row never reach Linux, it is turned
  off as well. Choosing another OS from the boot menu now and then doesn't
  count against it (since 2.2.3). Run `sudo scripts/set-mode.sh sync` to turn
  it back on.
- Secure Boot stays on. The binary is signed with a Machine Owner Key (MOK)
  you already have or create once, or a key in the firmware's db such as
  sbctl's (the reliable choice with systemd-boot).
- If anything goes wrong, Linux falls back to HPET, the same as it would
  without tscsync.
- In sync mode it refuses unfamiliar hardware (CPUs with `TSC_ADJUST`, without
  an invariant TSC, or outside the supported list) unless you opt in.

This is unofficial, low-level software. Read the code and use it at your own
risk; the MIT license applies.

## Requirements

- x86_64 UEFI system booting Linux with **GRUB**, **systemd-boot** or **rEFInd**
- GRUB: its config directory on ext2/3/4 or FAT (needed for the hang guard)
- systemd-boot and rEFInd: nothing extra; the settings and the hang guard are
  small files in `EFI/tscsync/` on the EFI system partition. Under rEFInd the
  installer also sets `exit=success`, because rEFInd shows the driver's
  default exit status (`EFI_ABORTED`, which systemd-boot needs for a quiet
  unload) as a yellow error.
- systemd
- Build tools: `gcc`, `make`, `binutils`, `curl`
- With Secure Boot: `sbsigntools` and an enrolled MOK, or your own `sbctl`
  keys
  ([docs/SECURE-BOOT.md](docs/SECURE-BOOT.md))

## Quick start

On Arch Linux, the [AUR package `tscsync`](https://aur.archlinux.org/packages/tscsync)
(maintained by mscaletjlb) installs the files under `/usr`; run
`tscsync-setup` to install into the boot loader, then follow the steps from
`tscsync-status` below. Its commands are named `tscsync-setup`,
`tscsync-set-mode` and so on instead of `scripts/*.sh`. From source:

```sh
git clone https://github.com/Zanasin/tscsync.git
cd tscsync
make                               # downloads and verifies gnu-efi, builds the GRUB and systemd-boot binaries
sudo scripts/install.sh            # installs in read-only measure mode
```

Shut down fully, power on, then:

```sh
tscsync-status
```

If the report shows cores out of sync (`BAD` lines in the survey), switch to
sync mode and reboot:

```sh
sudo scripts/set-mode.sh sync
```

Success looks like this in `tscsync-status`:

```
current clocksource : tsc
...
  RESULT: all APs in sync (Linux should keep the TSC)
```

A core marked `UNSURE` passed the warp test, but its offset reading was taken
over a slower round trip than usual, so tscsync cannot tell whether it is in
sync. The kernel's own check decides: if `current clocksource` is `tsc`, it
passed. The same goes for a core marked `BAD` with `(past the limit, no
warps)`: some machines keep the TSC at those offsets, others don't. If
Linux still drops the TSC, see [below](#if-linux-still-drops-the-tsc).

## Commands

| Command | What it does |
|---|---|
| `sudo scripts/install.sh [--measure]` | Detects the loader (BootCurrent/LoaderInfo, else grub.cfg, else a rEFInd install), the ESP and an *enrolled* signing key; installs in measure mode; reinstall keeps the current mode unless `--measure` |
| `sudo scripts/set-mode.sh measure\|sync\|off [--any-cpu] [--no-exit-success\|--exit-success] [--no-wide\|--wide] [--no-pause\|--pause=key\|--pause=N[s]] [--color\|--no-color]` | Switches mode for the next boot. Defaults are listed first in each group. `--wide` packs per-AP results across the console (the saved report keeps full lines); `--pause=N` waits up to N seconds (1-60, any key continues) before returning to the boot loader, and `--pause=key` waits for a key (systemd-boot and rEFInd only); colors are on by default (`--no-color` to disable). Non-defaults are kept across later changes |
| `tscsync-status` | Clocksource, kernel TSC messages with a one-line verdict on why the TSC was kept or dropped, and this boot's tscsync report |
| `sudo scripts/uninstall.sh` | Removes everything |
| `build/tscprobe` | Live per-core TSC offsets from Linux (read-only) |
| `sudo tools/idle-bench.sh 300` | Idle temperature, sleep states and CPU power, for before/after comparisons |
| `make check` | Fast installer policy tests (loader detect + signing key pick; synthetic keys) |
| `sudo make check-host` | Read-only host smoke against real BootCurrent / sbctl+DKMS keys (no ESP writes) |
| `vmtest/run.sh` | QEMU/OVMF VM suite via podman (needs `/dev/kvm`; where it is group-only, membership in the `kvm` group) |
| `make vmtest-secboot` | Opt-in Secure Boot OVMF smokes (heavy; needs CODE + sbsign/virt-fw-vars — see `vmtest/README-secboot.md`) |

## Recovery

- If a boot hangs in tscsync (the text stops for 30 s), hold power for 10 s
  and power on again. The hang guard skips tscsync and disables it.
- For anything else odd, run `sudo scripts/set-mode.sh off` or
  `sudo scripts/uninstall.sh`.
- If the boot loader itself becomes unusable (it shouldn't), boot a live USB
  and mount the partition holding the files. GRUB: delete `custom.cfg` in
  GRUB's config directory. systemd-boot: delete
  `EFI/systemd/drivers/tscsyncx64.efi` on the EFI system partition. rEFInd:
  delete `tscsyncx64.efi` from `drivers_x64` in rEFInd's folder.

## Updating

```sh
git pull && make
sudo scripts/install.sh            # keeps your current mode (since 2.2.1)
```

If tscsync was off (`set-mode.sh off`, or the hang guard switched it off), the
reinstall starts in measure mode.

## Sleep

tscsync runs only at boot, before Linux. On resume from deep sleep (S3) the
firmware resets the TSCs and jumps straight back into Linux, so tscsync does
not run, and whether the cores agree afterwards depends on the firmware. On a
Legion Pro 5 16ADR10 they do: 47 of 47 resumes kept the TSC on BIOS RLCN32WW,
and another 16ADR10 on RLCN33WW stays within ±24 cycles. On a Legion 7
16ACHg6 they don't: after every S3 resume CPU 0 is about 158 ms behind the
other cores, the same pattern as at boot but smaller, and Linux drops the TSC
(a Legion 5 gen 6 behaves the same way). Once Linux has marked the TSC
unstable it doesn't use it again until the next boot, so nothing run after
resume can bring it back. Suspend-to-idle (`s2idle`) keeps the TSCs running
and kept the TSC on 10 of 10 resumes on that Legion 7, where it works. Avoid
`tsc=reliable` as a workaround: it also skips the check at boot, so a failed
sync would go unnoticed.

Hibernation (S4) is different: resuming is a full boot, so tscsync does run.
`tscsync-hibernate.service` unmounts the EFI system partition before
hibernating (systemd-boot and rEFInd), mounts it again after resume, and
clears the hang guard, so that resumes don't count as boots that never reached
Linux (#16). It works through systemd (`systemctl hibernate`, or your
desktop). A script that writes to `/sys/power/state` itself has to run
`/usr/local/libexec/tscsync-hibernate pre` before and `... post` after.

## If Linux still drops the TSC

The `verdict` line of `tscsync-status` says which kernel check dropped it.

- **The kernel's warp check failed:** the cores were out of sync when Linux
  started. Check that the report says `mode=sync` and read its `RESULT` line.
- **Clocksource watchdog, frequency skew:** the warp check passed, so the sync
  held. Later the kernel compared the TSC with HPET over one half-second
  window, and something disturbed that window (on a ThinkPad E595, the skew
  flipped sign between boots while the TSC rate itself was steady). tscsync
  runs before Linux and can't affect this. The kernel option `tsc=nowatchdog`
  turns off only this later check; the warp check at boot stays on, so a
  failed sync still falls back to HPET. Don't use `tsc=reliable`: it skips the
  warp check too and would hide a failed sync.

`tsc=nowatchdog` also turns off the watchdog's later check for cores drifting
apart after boot, so add it only if the verdict shows frequency skew. On
Fedora with GRUB:

```sh
sudo grubby --update-kernel=ALL --args=tsc=nowatchdog
```

Undo with `--remove-args=tsc=nowatchdog`. Elsewhere, add it where the kernel
command line lives: `GRUB_CMDLINE_LINUX` in `/etc/default/grub`, then
regenerate `grub.cfg`; with systemd-boot, `/etc/kernel/cmdline` (used for
new kernels) and the `options` line of the current entry. After a reboot,
`tscsync-status` shows `(tsc=nowatchdog is set)`.

## After a BIOS update

Your vendor may fix the firmware. Run `sudo scripts/set-mode.sh measure` and
reboot: if every core reports `OK` without sync mode, you can uninstall
tscsync.

## Report your hardware

Whether it works or not, please open an issue with your model, BIOS version,
CPU and the output of `tscsync-status`. That builds the list in
[docs/HARDWARE.md](docs/HARDWARE.md) and shows vendors how widespread the bug
is.

## Background report

[docs/report/tsc-firmware-report.pdf](docs/report/tsc-firmware-report.pdf)
covers 80 boots of boot history from the Legion Pro 5. It explains why this
BIOS leaves the TSCs out of sync when the hardware can keep them in sync, and
makes the case for open firmware with safe, vendor-signed updates. The data
and scripts behind it are in [docs/report/](docs/report/).

## License

MIT, see [LICENSE](LICENSE). Firmware vendors are welcome to use the approach
or the code in their own firmware, which is where this should be fixed. The
report in `docs/report/` is under CC BY 4.0.

gnu-efi, downloaded at build time, is under its own BSD-style license.
