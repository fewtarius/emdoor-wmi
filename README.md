# emdoor-wmi - Linux hardware support for Nimo Axis laptops

A Linux kernel module for the Nimo Axis (and other Emdoor EmdAcpi-based laptops) that enables full hardware control through standard kernel interfaces. It talks to the laptop's embedded controller directly, bypassing the firmware's broken WMI methods, so every control works through interfaces that desktop tools and LED settings already understand.

## Features

- **Power mode switching** (`platform_profile`) - Switch between performance, balanced, and quiet modes. Each mode applies the firmware's own CPU power limits.
- **Fan monitoring & control** (`hwmon`) - Read fan RPM and switch between AUTO and MAX modes.
- **Battery charge thresholds** (`power_supply`) - Cap battery charge at any percentage to preserve battery health.
- **Per-zone keyboard RGB** (`led-class-multicolor`) - Control 4 keyboard zones plus 2 chassis side bars independently.
- **RGB animation modes** (`led-class`) - Switch between always, wave, breath, rainbow, reactive, and other effects.

## Technical approach

The EmdAcpi firmware exposes hardware controls through ACPI/WMI methods, but 14 of the 15 `WMxx` methods declare a 63-bit `BufferField` at offset `0x20` of an 8-byte argument buffer, which is structurally out-of-bounds. Linux ACPICA rejects the declaration with `AE_AML_BUFFER_LIMIT` before any case body runs and emits a kernel log error every probe; the unreferenced field is dead code and the firmware can't be patched. This driver routes around them in two ways, depending on whether the work can be done without the broken method. For the methods we actually need:

- `WMCC` / `WMBF` (power mode): **cannot** be replaced with EC IO. The mode lives in the AML integer `ECPM`, and the EC `PWMD` register at offset `0x7C` is an output, not an input - the firmware's `E004` ends with `PWMD = ECPM`, so anything written to `PWMD` is overwritten by the next `E004` while the power limits stay where they were. `ECPM` is only ever assigned inside `WMCC` and `WMBF`, and both are broken, so on Linux the mode is stuck at its declared default of 3 (Performance). Instead the driver loads `aml/epwr-fixed.asl` as an SSDT, which adds `\_SB.EWMI.EPWR`: a copy of `WMCC` with that single field length corrected. The firmware's method is left alone and nothing is written to the BIOS. `WMCC` and `WMBF` are never evaluated, so there are no ACPI errors.
- `WMDD` (battery charge ratio): EC's `MICP`/`MXCP` registers at offsets `0xBB`/`0xBC` carry the same values. We read/write those directly.
- `WMDA` (keyboard): declares a 0x50-byte local buffer so the bogus `BufferField` sits inside the buffer instead of past the end. `WMDA` parses cleanly; we evaluate it via `wmidev_evaluate_method()`.

EC register names and offsets are documented in `/home/deck/control/analysis/EC-RAM-MAP.md`. The full WMI call table and WMDD method internals are in `/home/deck/control/analysis/ACPI-FIRMWARE-EXTRACTION.md`.

## Supported hardware

| Vendor | Product |
| --- | --- |
| Nimo Direct INC. | N161L (Axis) |

DMI whitelist gates the bind at module init. `force_load=1` skips it for diagnostics on unrecognised hardware. **Do not** add this to a persistent config - add explicit DMI strings for new vendors instead.

## Modules

`emdoor-wmi.ko` - production driver. Always loaded.

## Subsystems

### Power mode (`platform_profile`)

Three profiles: `low-power`, `balanced`, `performance`. The driver calls `\_SB.EWMI.EPWR`, the fixed copy of the firmware's own `WMCC`, which stores the mode in `ECPM` and runs `E004` to apply the matching AMD power limits.

| `ECPM` | Profile | On AC: STAPM / fast PPT / slow PPT |
| --- | --- | --- |
| 1 | `low-power` (Quiet) | 55 W / 81 W / 70 W |
| 2 | `balanced` | 90 W / 115 W / 100 W |
| 3 | `performance` | 132 W / 160 W / 154 W |

`E004` scales the Performance limits down when the battery is below 50 % and again below 20 %, and picks different values on battery.

Measured on an N161L with a 24-thread load, cooling between runs: 159 W peak package power in `performance`, 114 W in `balanced`, 59 W in `low-power`. Before the EPWR overlay all three read 159-160 W regardless of the profile written.

The SSDT is loaded once at probe and stays loaded until reboot, so unloading and reloading the module reuses it. `epwr-fixed.h` is committed generated from `aml/epwr-fixed.asl`; run `aml/build.sh` after editing the `.asl`.

### Fan control (`hwmon`)

`hwmon` device `emdoor_fan` on platform device `emdoor-power`. Found via `ls /sys/class/hwmon/`.

| Attribute | Access | Description |
| --- | --- | --- |
| `fan1_input` | ro | RPM (EC `FN1H`/`FN1L` at 0x76/0x77) |
| `fan_mode` | rw | 1 = AUTO, 2 = MAX (EC `TLID` at 0x32; requires XXTT arm sequence) |

On probe the driver forces fan mode to AUTO. EC's `TLID` register is undefined at first power-on; the BIOS leaves it at MAX. Forcing AUTO eliminates the boot-time mismatch between firmware idle behaviour and the value visible through `fan_mode`.

### Power limits (`hwmon`) - not working

`power[1-6]_cap` write-only, microWatts. **These currently have no effect.** Writes return success and the values are accepted, but package power does not change: capping `power1_cap` at 60 W on an N161L still measured 159 W peak under a 24-thread load, identical to uncapped.

The sub-code map is right - `0x05`/`0x06`/`0x07`/`0x2E`/`0x32` are exactly what the firmware's `E002` uses - but the transport is not. `E002` calls `ALIB (0x0C, buffer)`, which is a message-based interface into the AMD SMU mailbox (`OperationRegion(A001, SystemIO, 0x80, 0x04)`, then a SystemMemory region at the AGRB base). The driver instead writes ports `0x72`/`0x73`, which are `CMS0`/`CMS1`, the EC's own mailbox used by `CMSW` for unrelated settings. Nothing on the other end is listening for power limits.

| `hwmon` attr | sub-code | Meaning |
| --- | --- | --- |
| `power1_cap` | 0x05 | PL1 (sustained) |
| `power2_cap` | 0x06 | PL2 (short turbo) |
| `power3_cap` | 0x07 | PL3 (peak) |
| `power4_cap` | 0x2E | PL1_DUP (firmware mirror of PL1) |
| `power5_cap` | 0x32 | SYS_PL (system total) |
| `power6_cap` | 0x13 | GPU_PL |

Note that the profile switch already sets all of these for you: `E004` writes the whole table for the selected mode (see [Power mode](#power-mode-platform_profile)). Manual caps would only be needed to deviate from the firmware's numbers, and any cap is also re-applied over by the next `E004`. Fixing the transport means implementing the SMU mailbox, which spins waiting for the SMU to ack; a wrong message id can hang the call. Tracked separately.

### Battery charge thresholds (`power_supply`)

The driver registers as a `power_supply` extension on the existing `BAT0` (or `BAT1`-`BAT4` if `BAT0` is absent) via the ACPI `battery_hook` mechanism. The new properties appear on `BAT0` with no additional configuration:

```
/sys/class/power_supply/BAT0/charge_control_start_threshold   rw   MICP (0xBB)
                                              end_threshold    rw   MXCP (0xBC)
```

EC semantics (per `WMDD` case 2 in DSDT):
- `end_threshold = N` writes `MXCP = N` and `MICP = N - 1`
- `start_threshold = M` writes `MICP = M`; the kernel rejects writes where `start >= end`

Defaults read at boot: `MICP=0, MXCP=100` (no charge limit). All four EC firmware dumps in `/home/deck/control/` confirm this.

### Keyboard RGB (`led-class-multicolor`)

6 zones: 4 keyboard zones (F1..F12 area split into 4 quadrants) + 2 chassis side bars. Each is a multicolor LED class device at `/sys/class/leds/emdoor:multicolor:zone{1..4}` and `/sys/class/leds/emdoor:multicolor:bar-{left,right}`. Standard `multi_intensity` attribute: `R G B`, three integers 0-255.

Animation modes live on a virtual LED class device `/sys/class/leds/emdoor:rgb:mode/`:

| `mode` | EC behaviour |
| --- | --- |
| `always` | static, per-zone RGB |
| `twinkle`, `wave`, `breath`, `colorcycle`, `reactive`, `ripple`, `spiralrainbow`, `rainbowripple` | dynamic; EC owns animation timing |
| `off` | LEDs off |
| `reset` | factory state |

`modes` lists every valid value. SteamOS's `70-steam-jupiter-leds.rules` chowns the `mode` file to `deck:deck` so Decky Loader can switch modes without root.

The driver does **not** apply an initial RGB state on probe; hardware is left as the firmware last had it, so `rmmod`/`insmod` does not stomp user colours.

## Build

```sh
cd /home/deck/control/emdoor-wmi
make
```

The `Makefile` builds against `/lib/modules/$(uname -r)/build` by default. Override with `KDIR=...`.

## Install via DKMS (recommended)

DKMS (Dynamic Kernel Module Support) automatically rebuilds the module when a new kernel is installed.

### Prerequisites

Install DKMS and kernel headers for your distribution:

```sh
# Debian/Ubuntu
sudo apt install dkms linux-headers-$(uname -r)

# Fedora
sudo dnf install dkms kernel-devel-$(uname -r)

# Arch
sudo pacman -S dkms linux-headers
```

### Installation

```sh
cd /home/deck/control/emdoor-wmi
sudo ./dkms-install.sh
```

The helper script copies the source to `/usr/src/emdoor-wmi-<version>/`, adds it to DKMS, builds for the current kernel, and installs it.

### DKMS commands

```sh
# Check status
sudo ./dkms-install.sh status
# or: dkms status -m emdoor-wmi

# Rebuild for current kernel only
sudo ./dkms-install.sh build

# Remove from DKMS (uninstalls from all kernels)
sudo ./dkms-install.sh remove
```

### Manual DKMS steps (if not using the helper script)

```sh
VERSION=$(cat VERSION)
sudo cp -r . /usr/src/emdoor-wmi-${VERSION}/
sudo dkms add -m emdoor-wmi -v ${VERSION}
sudo dkms build -m emdoor-wmi -v ${VERSION}
sudo dkms install -m emdoor-wmi -v ${VERSION}
```

## Load (manual, without DKMS)

```sh
sudo insmod /home/deck/control/emdoor-wmi/emdoor-wmi.ko
```

udev auto-loads `emdoor-wmi` on boot once installed; the DMI whitelist gates the bind.

## Diagnostics

```sh
# Power mode
cat /sys/class/platform_profile/platform-profile-0/profile
echo balanced | sudo tee /sys/class/platform_profile/platform-profile-0/profile

# Fan
HWMON=/sys/class/hwmon/hwmon$(ls /sys/class/hwmon/ | grep -o '[0-9]*' | head -1)
cat $HWMON/fan1_input
echo 1 | sudo tee $HWMON/fan_mode     # AUTO

# Battery charge limits
cat /sys/class/power_supply/BAT0/charge_control_end_threshold
echo 80 | sudo tee /sys/class/power_supply/BAT0/charge_control_end_threshold

# RGB
echo 255 0 0 | sudo tee /sys/class/leds/emdoor:multicolor:zone1/multi_intensity
echo wave | sudo tee /sys/class/leds/emdoor:rgb:mode/mode

# Watch the kernel ring buffer
sudo dmesg -w | grep -E 'emdoor|EmdAcpi'
```

### Probe messages

| Message | Meaning |
| --- | --- |
| `loaded fixed power-mode method as EPWR` | SSDT accepted; power mode now writable |
| `power mode via EPWR, current mode=N` | EPWR answers; N is the mode `ECPM` holds |
| `EmdAcpi power bound (fan=AUTO)` | Power subsystem up, fan forced to AUTO |
| `EmdAcpi charge control attached to BAT0` | Charge threshold extension registered |
| `EmdAcpi keyboard backlight bound (type=4zone max=0 mode=always)` | Keyboard WMI driver bound |
| No ACPI BIOS Errors at probe | Confirmed: driver doesn't evaluate broken WMI methods |

If `EmdAcpi power bound` doesn't appear, the DMI whitelist didn't match - try `force_load=1` to confirm.

## EC register map

Authoritative source: the `OperationRegion (ECF2, EmbeddedControl, Zero, 0xFF)` field declaration in `../acpi_dump/DSDT.dsl`.

Registers the driver uses:

| Offset | Name | Use |
| --- | --- | --- |
| 0x30 | XXTT | Fan control arm (write 0x11 before TLID) |
| 0x32 | TLID | Fan mode (1=AUTO, 2=MAX) |
| 0x76/0x77 | FN1H/FN1L | Fan 1 RPM |
| 0x79/0x7A | FN2H/FN2L | Fan 2 RPM |
| 0x7C | PWMD | Power mode the firmware applied (1=quiet, 2=balanced, 3=performance) |
| 0xBB | MXCP | Max charge percent |
| 0xBC | MICP | Min charge percent |

`PWMD` is published by the firmware, not consumed by it: `E004` ends with `PWMD = ECPM`. Read it to see what the firmware is doing, never write it.

There is no `ECWR` in EC RAM. The AML name `ECWR` lives in `OperationRegion (ECMM, SystemMemory, 0xFEFF0400, 0x100)` at offset `0x80`. `ECF2` has a gap between `FN1L` (0x77) and `Offset (0x79)`; offset 0x78 is writable but unread by the firmware.

## Credits

- **[nimo-axis-linux-fixes](https://github.com/Andycodeman/nimo-axis-linux-fixes)** (`Andycodeman`, `nimo-wmi`, GPL-2.0-or-later) for the power-mode fixes.

## License

SPDX-License-Identifier: GPL-2.0-or-later.
