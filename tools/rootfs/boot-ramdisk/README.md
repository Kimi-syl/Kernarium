# Guest boot ramdisk

Linux guests boot through a throwaway initramfs instead of a startup script
typed onto the kernel command line or edited into the image. This directory
owns that contract: the accepted base archives, the generic per-run `/init`
and the parameters it reads.

## Archive layout

The initrd is `pad4(base) || segment`:

- the **base** is the accepted `uml-boot-base-<arch>.cpio.gz` for the guest's
  userspace architecture ([starter producer](../starter/README.md)): static
  BusyBox, e2fsprogs, and a stub `/init` that prints `UML_BOOT_BASE_ERROR:` and
  exits so a boot without a per-run segment stops;
- the **segment** is an uncompressed newc archive (`UML::BootInitramfs`) holding
  `/init`, `/boot.env`, and any `/payload/...` files.

The kernel unpacks both into one ramfs root (segment files replace base files of
the same name). The segment must follow a 4-byte-padded base or the kernel drops
it. Keep payloads small: the whole initrd sits in boot memory during unpack.

## Per-run `/init`

[`init`](init) mounts devtmpfs/proc/sysfs and the root image, installs `/payload`,
and `switch_root`s into the entry as PID 1 (`UML_BOOT_SWITCH_ROOT:<entry>` or
`UML_BOOT_ERROR:<reason>`). It owns the `/boot.env` keys and defaults (unknown
keys fail). A docker guest always boots the simplified fallback init it
installs at `/usr/local/libexec/kernarium-init`
(`UML_BOOT_ENTRY:forced-simplified-init`), even if the guest later installs
systemd: a docker image carries no init contract, and the acquired systemd
boots to a tty1 getty behind a blank framebuffer with no usable login. The
trade is that packages expecting systemd (dbus, timers, `systemctl`) do not
run; touching `/etc/kernarium/use-system-init` in the guest opts back into
the tree's own init. Tar and full-image guests keep their own init. When the
entry is `/sbin/init` but the tree carries none (Debian and Ubuntu container
images ship no init), it boots systemd directly if the tree has it, else the
same fallback init (`UML_BOOT_ENTRY_FALLBACK:<entry>`): a root shell on the
serial console with working poweroff/reboot. A cached archive guest that
installs systemd after first unpack also gets `serial-getty@ttyS0` enabled
with root autologin on every boot (`UML_BOOT_SERIAL_GETTY:ensured` when
written), with the stock unit's `dev-ttyS0.device` dependency reset so
agetty opens the devtmpfs node even while udev is half-configured. That guest also gets a small service manager
(`kernarium-service`, also linked as `/usr/local/sbin/service` shadowing any
real `service` command via PATH precedence -- `UML_BOOT_SERVICE:shadowed`, or
`kept-foreign` when that path holds the guest's own file; init.d scripts pass
through, so nothing is lost) on every boot: definitions in `/etc/kernarium/services/<name>.conf` (foreground
`command=`, optional `user=`/`workdir=`/`env_file=`/`respawn=`/`depends=`) or
an existing `/etc/init.d/<name>` script, `service <name>
start|stop|restart|status|enable|disable|logs`, enabled services started in
the background at boot (`UML_BOOT_SERVICES:started=N failed=M`) and stopped
before shutdown sync; pid files and logs live in `/run/kernarium-services/`.
It is deliberately not systemd: no socket activation or cgroup limits, and
`depends=` is start order only. Before `switch_root` it also neutralises every absent-device stall a full
image can carry -- `fstab` and `crypttab` entries naming a device the guest
does not have (a Fedora image's `/boot` and `/boot/efi` partitions, a LUKS
volume left behind), mount/automount/swap units whose `What=` device is
absent, and the GPT auto-generator when no attached disk has a GPT -- each
of which would otherwise stall systemd on a 45s device timeout every boot;
present devices and pseudo-filesystems stay, a mask left on a shipped unit
is removed again (`UML_BOOT_UNIT_UNMASKED:`) once its device is present,
and the log lines
(`UML_BOOT_BLKID:`, `UML_BOOT_FSTAB:` including `absent`/`symlink`,
`UML_BOOT_FSTAB_LINE:`/`UML_BOOT_FSTAB_VERIFY:` re-reading the file systemd
will see, `UML_BOOT_CRYPTTAB:`, `UML_BOOT_UNITS:`) say what was changed and
prove the edit landed. The ramdisk path may only use applets the pinned
base links (`verify_base.py` `REQUIRED_LINKS`); anything else fails
silently on device, as `head` did. It also leaves every guest a resolver that can answer: an
`/etc/resolv.conf` naming no nameserver (missing, empty, comments only, or a
dangling stub symlink in a tree with no systemd) is written with the SLiRP
user network's resolver (`10.0.2.3`, then `1.1.1.1`) on every boot, while one
already naming a nameserver and systemd-resolved's stub symlink are kept
(`UML_BOOT_RESOLV:`); a fallback-init guest's `eth0` lease is set from the
ramdisk before `switch_root` and reported as `UML_BOOT_NET:`. Root
overlay modes: `tmpfs` (throwaway overlay, Kernarium's
default), `ext4` (formatted afresh on the named device, erasing prior contents),
and `none` (read-write root directly, as in [`../starter/boot.env`](../starter/boot.env)).

A payload replaces an image file at the same path and must not traverse an image
symlink (for merged `/usr`, target `/usr/lib/...`, not `/lib/...`).

## Harness session

[`session`](session) prepares a disposable run on images that do not configure
one themselves: installed at `/usr/local/libexec/uml-session` with parameters at
`/etc/uml-session.env` (`session` owns the `UML_SESSION_*` keys) and run as PID 1.
It prints `UML_SESSION_READY:<entry>` (or `UML_SESSION_ERROR:<reason>`) and
execs `/bin/sh` or `systemd`, or runs any other entry as a workload, prints
`UML_SESSION_EXIT:<status>`, syncs, and powers off. Because it mounts over `/tmp`
and `/run`, payloads read by a session live elsewhere (conventionally
`/usr/local/libexec`).

## Launchers

`uml-darwin` and Kernarium's Linux runtime
([Kernarium/README.md](../../../Kernarium/README.md#guest-boot)) embed the
accepted base and default `init` (`--guest-init` and `--guest-file` customize
them; `uml-initramfs` writes the same archive standalone). Naming `init=` or
`initrd=` on the kernel command line leaves boot to the caller; combining
`initrd=` with `--guest-*` is an error. Android boots its own ramdisk and does
not use this.

## Accepting a base

`accepted-<arch>.env` pins each base's release, file, size, and SHA-256; builds
read from `.build/rootfs/<release>/<file>` or `UML_BOOT_BASE_ARCHIVE` and refuse
mismatches. Publish a new release under a new name rather than replacing an
accepted one. The verifier checks the archive's entry names, modes, owners
and device numbers, the required link targets, and the static ELF programs:

```sh
tools/rootfs/boot-ramdisk/verify_base.py --descriptor accepted-aarch64.env \
  --archive /path/to/uml-boot-base-aarch64.cpio.gz
```
