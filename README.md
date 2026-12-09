# op15r-ksu-kernel, branch `nova`

SukiSU Nova kernel for the **OnePlus 15R** (`CPH2767` / `OP612DL1`, Snapdragon SM8845, ColorOS/OxygenOS 17
`CPH2767_17.0.1.200`), built from the exact Google GKI tree the stock kernel comes from
(`android16-6.12-2026-03_r70`, commit `5fd39602326e`, Linux 6.12.69; firmware 17.0.0.106 used r54 `242e1a07f878`). The `main` branch of this repository
still builds the official tiann/KernelSU variant.

## What is in the kernel

| Area | Content |
|---|---|
| Root | SukiSU Nova, Forgejo `builtin` branch, built in. KPM on. Only the official Nova manager signing key is trusted (upstream also trusts four other keys, one of them a public dummy keystore). |
| Hiding | SUSFS (`gki-android16-6.12`), logging off. NoMount v2.3.1. Unicode bypass fix. `/proc/config.gz` has every root-related line removed. The kernel reports the stock release string and build date by itself (`uname -r`, `uname -v`, `/proc/version`, module vermagic). ADB / JDWP sockets are hidden from apps. KernelSU prints nothing to dmesg. |
| Protection | Baseband Guard LSM (blocks writes to modem / bootloader partitions). |
| Network | BBRv3 as default congestion control, CUBIC and BBRv1 selectable, `fq_codel` as default qdisc, `fq` available, WireGuard. |
| Memory | MGLRU on. Stock OnePlus zram module and its settings are not touched. |
| Gaming | NTSync (`/dev/ntsync`) for Winlator / GameHub. Optional. |
| Tuning | The WildKernels 18-patch set that has been running on this phone. Optional. |
| Stock baseline kept | AutoFDO profile, kCFI, shadow call stack, pointer authentication, MTE, BTF, sched_ext, HZ=250. Asserted in CI. |

## Build variants (Actions -> "Build OP15R SukiSU Nova Kernel")

| `lto` | `rust_mode` | Result |
|---|---|---|
| `thin` | `auto` | Recommended daily driver. Same recipe as the kernel that has been running on the phone. Rust is off, so the C ashmem driver replaces the Rust one and `rust_binder.ko` is not built. |
| `full` | `auto` | Full LTO. `full_lto_inline=0` is the setting that is known to fit and boot. `default` lets LLVM inline freely and may exceed the bootloader limit; the size gate decides. |
| `none` | (ignored) | Google's own recipe: no LTO, Rust on, gendwarfksyms. Closest to stock. |
| `thin` / `full` | `keep` | **Experimental.** Rust is kept together with LTO. See below. |

Other inputs: `nova_ref` (another commit of Nova's `builtin` branch), `max_image_mib` (bootloader size gate,
47.0), `hide_adb`, `ksu_quiet`, `ntsync`, `bbrv3`, `tuning`, `unicode`.

### Stealth switches

- `hide_adb`: `/dev/socket/adbd` and the `@jdwp-control` socket cannot be listed, looked up or connected to by
  app UIDs (10000 and up), and are filtered from `/proc/net/unix`. Compiled in, no module or boot script.
  It does not change the `adb_enabled` setting or system properties, and Android Studio cannot attach a
  debugger to apps on the phone while it is active. `adb shell` keeps working.
- `ksu_quiet`: `CONFIG_KSU_NOPRINTK`. Turn it off for a build you want to debug root problems with.
- `quiet_extra` (default off, see "Boot results on the phone"): NoMount's kernel messages and its key-type
  line, the Baseband Guard banner and its name in the `LSM: initializing` line are not printed, and lines
  that userspace writes to the kernel log are dropped if they name a root component.
- Stock identity is always on. `STOCK_RELEASE` in `pins.env` is the phone's real stock `uname -r`.
  `STOCK_UTS_TIMESTAMP` is derived (committer time of the stock kernel commit, which is what stamped Kleaf
  builds use) and should be replaced if the real stock `uname -v` is ever captured. With the kernel carrying
  these strings, turn runtime uname spoofing off in the SUSFS companion module (or set it to the same values):
  a spoof with a made-up release string is worse than none.

### Why Rust and LTO normally exclude each other

Stock GKI 6.12 ships with **no LTO and Rust on**. The tree's Kconfig refuses Rust with LTO for two reasons:

1. `RUST` needs `GENDWARFKSYMS` when `MODVERSIONS` is on, and gendwarfksyms needs ELF objects, which LTO
   bitcode is not.
2. `RUST` with `DEBUG_INFO_BTF` needs `!LTO`. Android turns Rust objects into LTO bitcode, Rust debug info
   then lands in C compile units, pahole cannot filter it out any more, and the kernel cannot parse its own BTF.

`rust_mode=keep` works around both: Rust objects are compiled to native code exactly as in the non-LTO stock
build (so they never mix with C in the LTO link and BTF stays clean), and symbol versions fall back to
genksyms. Rust is built without debug info in this mode, because pahole merges all compile units of an LTO
kernel and can then no longer filter Rust out. C code is still fully LTO-optimised. `verify.sh` inspects the `.BTF` section of `vmlinux` and fails
the build if any Rust type name is in it. This variant has not been proven on the phone yet.

## Size limit

Earlier builds for this phone established a bootloader ceiling of about 47 MiB for the `image_size` field of
the arm64 `Image` header, so every build is gated at `max_image_mib` (default 47.0). The boot partition
itself is 96 MiB.

## Vendor modules

The phone loads about 680 vendor and GKI modules that were built against the stock kernel. With LTO the symbol
CRCs cannot be the stock ones (gendwarfksyms is unavailable), so `configure.sh` makes a CRC mismatch
non-fatal, removes the protected-exports lists and turns `MODULE_SIG_PROTECT` off. Android's rule that
unsigned modules may only import KMI symbols stays in force by default, so six Google-signed `system_dlkm`
modules are refused (`usbserial`, `ftdi_sio`, `cdc-acm`, `9pnet_fd`, `rfcomm`, `rust_binder`): this kernel
does not have Google's signing key. `module_unprotect` (default off) lifts the rule for all of them or for
all except `rust_binder`; see "Boot results on the phone". This is the same arrangement
the phone has been running with all of its modules loaded. CFI integer normalisation stays on (asserted), so
indirect calls between the kernel and stock modules keep matching.

## Boot results on the phone (2026-12-01)

| Build | Recipe | Result |
|---|---|---|
| H | `lto=none`, stealth additions, `quiet_extra` off, `module_unprotect` off | Boots. Full on-device audit passed. |
| H2 | H + `quiet_extra` + `module_unprotect=all` | Hangs at the first logo. |
| G | `lto=thin`, `rust_mode=keep`, + `quiet_extra` + `module_unprotect=all` | Hangs at the first logo. |

H2 differs from H only by those two switches, so one of them breaks boot. Until test builds with one switch
each have been tried, both stay off by default. Whether Rust + ThinLTO (`rust_mode=keep`) boots is therefore
still unknown: G never ran without the two switches.

## Files

- `pins.env`: every upstream and its commit.
- `config/required.txt`: options written into `gki_defconfig` and asserted against the final `.config`.
- `scripts/integrate.sh`: all source changes. `scripts/configure.sh`: defconfig and Kleaf wiring.
- `scripts/config_stealth.awk`: filter for the config embedded as `/proc/config.gz`.
- `scripts/verify.sh`: build gate. `scripts/verify-device.sh`: run on the phone after flashing.
- `scripts/ashmem-c/`: Google's C ashmem driver, used when Rust is off.

## Flashing

1. Back up the current boot image first, for example as root on the phone:
   `dd if=/dev/block/by-name/boot$(getprop ro.boot.slot_suffix) of=/sdcard/boot-backup.img`
2. Install the `SukiSU_Nova_*.apk` from the same build. The official KernelSU manager does not manage a Nova
   kernel.
3. Flash `*-AnyKernel3.zip` with a kernel flasher app or from the manager. It writes only `boot` of the active
   slot and refuses any device other than the OnePlus 15R.
4. After reboot: `su -c sh verify-device.sh`.

If the phone does not boot, flash the backup from fastboot: `fastboot flash boot boot-backup.img`.
