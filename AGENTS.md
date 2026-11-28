# AGENTS.md

Developer reference for emdoor-wmi. Project methodology in `.clio/instructions.md`.

## Project Overview

**emdoor-wmi** is an out-of-tree Linux kernel module for the Emdoor EmdAcpi ACPI firmware on Nimo, Xuanpai, and MetaMech laptop PCs.

- **Language:** C (Linux kernel)
- **Architecture:** Two platform drivers (power + charge) and one WMI driver (keyboard) in a single module. EC IO only; no WMI evaluation for power or charge.
- **License:** GPL-2.0-or-later
- **Target kernel:** Linux 6.x+
- **Companion:** `../ecwmi/` is a separate diagnostic-only module.

Prior firmware analysis lives in `../analysis/` (DSDT dump, EC RAM map, WMI call table). Refer to those when working on EC registers or WMI methods.

## Layout

```
emdoor-wmi.c          single source file, all 3 subsystem drivers
Makefile              kbuild entry point
test_zones.sh         interactive keyboard zone identifier
README.md             user-facing: what it does, sysfs paths, build, load
epwr-fixed.h          generated AML for the power-mode overlay (do not edit)
aml/epwr-fixed.asl    source for epwr-fixed.h
aml/build.sh          iasl + xxd; run after editing the .asl

../ecwmi/ecwmi.c      ECWR trigger + raw PWMD/TLID sysfs
../ecwmi/Makefile
../analysis/EC-RAM-MAP.md            DSDT field map (offset + name)
**Note:** `../analysis/EC-RAM-MAP.md` is an early annotation that mislabels
0xBB/0xBC. The DSDT's `OperationRegion(ECF2)` field declaration in
`../acpi_dump/DSDT.dsl` is the source of truth.
../analysis/ACPI-FIRMWARE-EXTRACTION.md  WMI call table + WMDD internals
../analysis/LINUX-IMPLEMENTATION-MAP.md  design notes from before the driver existed
../acpi_dump/DSDT.dsl                decompiled DSDT (canonical AML reference)
```

Why one source file? The three subsystems share EC IO helpers (`emd_ec_read`/`write`, `emd_cms_write`), the DMI whitelist, and `emd_wmi_call` (used only by the keyboard). No build complexity worth splitting.

## Driver Structure

```
emdoor-wmi.ko
├── emdoor-power          platform_device `emdoor-power`
│   ├── platform_profile  /sys/class/platform_profile/platform-profile-0/
│   └── hwmon `emdoor_fan`
│       ├── fan1_input, fan_mode (RO/RW)
│       └── power[1-6]_cap (WO, microWatts via CMS mailbox)
│
├── emdoor-charge         platform_device `emdoor-charge`
│   └── power_supply ext on ACPI BAT0/1/2/3/4
│       charge_control_start_threshold, charge_control_end_threshold
│
└── emdoor-kbd            WMI GUID 8600ACCE-FB9B-443E-86F4-3C867398AAE5
    ├── 6× emdoor:multicolor:{zone1..4,bar-left,bar-right}
    └── emdoor:rgb:mode (control surface for animation mode)
```

Three modules in one: power + charge are platform drivers backed by `platform_device_register_simple`; keyboard is a WMI driver because that's the only way to reach `WMDA`.

`module_init` order: DMI check -> platform_device + driver for power -> platform_device + driver for charge -> wmi_driver_register for keyboard. Cleanup is reverse order.

## EC Registers

Authoritative source: the `OperationRegion(ECF2, EmbeddedControl, Zero, 0xFF)`
field declaration in `../acpi_dump/DSDT.dsl`. `../analysis/EC-RAM-MAP.md` is an
early annotation and gets some names wrong; trust the DSDT. Registers the driver
touches:

| Offset | Name | Purpose |
| --- | --- | --- |
| 0x30 | XXTT | Fan control arm; write 0x11 before TLID |
| 0x32 | TLID | Fan mode (1=AUTO, 2=MAX) |
| 0x76/0x77 | FN1H/FN1L | Fan 1 RPM (big-endian) |
| 0x79/0x7A | FN2H/FN2L | Fan 2 RPM (big-endian) |
| 0x7C | PWMD | Power mode the firmware applied (1=quiet, 2=balance, 3=perf). Read-only in practice. |
| 0xBB | MXCP | Max charge percent (firmware enforces MICP = MXCP - 1) |
| 0xBC | MICP | Min charge percent |

There is no ECWR in EC RAM. The AML name `ECWR` is in
`OperationRegion(ECMM, SystemMemory, 0xFEFF0400, 0x100)` at offset `0x80`, not
in `ECF2`, which gaps from `FN1L` (0x77) to `Offset (0x79)`. EC RAM 0x78 is
writable and reads back what you put there, but nothing in the firmware reads
it. An earlier version of this driver pulsed 0x78 believing it re-tuned the
power limits; it did nothing.

CMS mailbox (for `power[1-6]_cap`): cmd port 0x72, data port 0x73, ALIB command
0x0C. Sequence: `outb(0x0C, 0x72) -> udelay(1) -> outb(reg, 0x73) -> udelay(1) -> outl(value, 0x73) -> udelay(10)`.
Ports 0x72/0x73 are `CMS0`/`CMS1` (`OperationRegion(DEB0, SystemIO, 0x72, 0x02)`),
which is the EC's own mailbox. See "Power limits are broken" below.

The DSDT's `OperationRegion(ECF2)` field declaration (around line 8766) names
0xBB as MXCP and 0xBC as MICP. The firmware's WMDD method mirrors this:
`ECWT(Arg2, MXCP); ECWT(Arg2 - 1, MICP)`. The driver's register defines
match the DSDT exactly — do not "correct" the apparent swap; it is correct.
Empirical check: `echo 100 | sudo tee /sys/class/power_supply/BAT0/charge_control_end_threshold`
must leave `ectool -r 0xBB` = 100 and `ectool -r 0xBC` = 99. If the values
are inverted, the driver has regressed to the wrong mapping.

## Power mode: the EPWR overlay

Power mode cannot be done with EC IO. The mode lives in the AML integer `ECPM`
(`Name (ECPM, 0x03)`), and `E004` ends with `PWMD = ECPM`: PWMD is an output the
firmware publishes. Writing PWMD changes the number you read back and nothing
else. `ECPM` is assigned only inside `WMCC` and `WMBF`, and both are broken, so
on Linux `ECPM` is pinned at its default 3 (Performance) forever.

`emd_power_init()` loads `aml/epwr-fixed.asl` (embedded as `epwr-fixed.h`) with
`acpi_load_table()`. It adds `\_SB.EWMI.EPWR`, a copy of `WMCC` with the single
bad field length corrected, and drops the `Debug =` write so profile reads don't
spam the ACPI debug object. `WMCC` and `WMBF` are never evaluated.

Regenerate the header with `aml/build.sh` after editing the `.asl`. The header
is committed so DKMS builds don't need `iasl`.

Do not add a `WMCC` probe to "use the firmware's method when the BIOS is fixed".
The probe is exactly what makes ACPICA log `ACPI BIOS Error` on every boot, and
EPWR is a faithful copy, so it is equally correct on fixed firmware.

The table `E004` applies, on AC:

| `ECPM` | Profile | STAPM / fast PPT / slow PPT |
| --- | --- | --- |
| 1 | low-power | 55 / 81 / 70 W |
| 2 | balanced | 90 / 115 / 100 W |
| 3 | performance | 132 / 160 / 154 W |

Empirical check, 24-thread load, cooling between runs: `performance` must peak
around 159 W, `balanced` around 114 W, `low-power` around 59 W. If all three
read ~159 W, the overlay is not loading and the driver is back to writing PWMD.

```bash
P=/sys/class/platform-profile/platform-profile-0/profile
PW=$(ls /sys/class/hwmon/hwmon*/power1_average | head -1)   # k10temp PPT
for m in performance low-power balanced; do
  echo $m | sudo tee $P >/dev/null
  for i in $(seq 1 24); do timeout 9 bash -c 'while :; do :; done' & done
  sleep 4; peak=0
  for i in $(seq 1 10); do v=$(cat $PW); [ "$v" -gt "$peak" ] && peak=$v; sleep .5; done
  echo "$m: $((peak/1000000))W"; wait
done
```

## Power limits are broken

`power[1-6]_cap` writes succeed and do nothing. Capping `power1_cap` at 60 W
still measures 159 W under load. The sub-code map (0x05/0x06/0x07/0x2E/0x32)
matches the firmware's `E002`, but `E002` reaches them through `ALIB (0x0C,
buffer)`, which is a message interface into the AMD SMU mailbox
(`OperationRegion(A001, SystemIO, 0x80, 0x04)`, then a SystemMemory region at
the AGRB base). The driver writes CMS0/CMS1 instead, where nothing is listening
for power limits. Fixing this means implementing the SMU mailbox: `A018` spins
on a handshake, so a wrong message id hangs. Not yet done.

## Why EC IO Elsewhere

The EmdAcpi `WMxx` methods declare a 63-bit `BufferField` at offset `0x20` of an 8-byte buffer - structurally out of bounds. Linux ACPICA rejects with `AE_AML_BUFFER_LIMIT`, generating an `ACPI BIOS Error` log every probe. We cannot patch the BIOS.

We route around the broken methods:
- `WMCC`/`WMBF` (power-mode): no EC equivalent exists. Fixed AML overlay, see above.
- `WMDD` (charge ratio): EC's MICP/MXCP (0xBC/0xBB) carry the same values. Direct EC IO.
- `WMDA` (keyboard): well-formed (0x50-byte local buffer). Evaluated via `wmidev_evaluate_method()`.

There is no `quirk_broken_wmbf` flag any more. Power and charge never probe broken WMI methods; no ACPI errors at load.

## Code Style

Linux kernel coding style (tabs, K&R braces, 100-col soft limit, C89-compatible). `pr_fmt` at top, `dev_*` for per-device logs, `pr_*` for module-level. Pack on-wire structs with `__packed`. Use `devm_*` for everything with a clear device lifetime.

Naming:

| Prefix | Meaning |
| --- | --- |
| `emd_` | module-local functions |
| `EMD_` | module-local constants/macros |
| `emd_power_*` | power subsystem |
| `emd_charge_*` | charge subsystem |
| `emd_kbd_*` | keyboard subsystem |

## Patterns

### EC IO

```c
static int emd_ec_read(struct device *dev, u8 reg, u8 *val)
{
    int ret = ec_read(reg, val);
    if (ret)
        dev_err(dev, "EC read 0x%02x failed: %d\n", reg, ret);
    return ret;
}
```

`ec_read`/`ec_write` are exported by `CONFIG_ACPI_EC`. The ACPI EC driver serialises them internally; no extra locking needed. CMS mailbox writes (ports 0x72/0x73) bypass the EC driver and need their own udelay sequence.

### hwmon chip info

Standard hwmon attributes via `hwmon_chip_info` + `hwmon_ops` callbacks. Custom attributes that don't fit standard channels go in an `extra_groups` array:

```c
static const struct hwmon_ops emd_hwmon_ops = {
    .is_visible = emd_hwmon_is_visible,    /* returns 0 or S_IWUSR/S_IRUSR */
    .read       = emd_hwmon_read,
    .write      = emd_hwmon_write,
};

priv->hwmon_dev = devm_hwmon_device_register_with_info(
    &pdev->dev, "emdoor_fan", priv,
    &emd_hwmon_chip_info, emd_hwmon_extra_groups);
```

Channel configs: `HWMON_F_INPUT` for fan RPM, `HWMON_P_CAP` (write-only, microWatts) for power caps.

### power_supply extension on ACPI BAT0

Use `devm_battery_hook_register()` to find the ACPI battery and attach a `power_supply_ext`. Adds properties to the existing BAT0 instead of registering a duplicate:

```c
static int emd_charge_add_battery(struct power_supply *psy,
                                  struct acpi_battery_hook *hook)
{
    struct emd_charge_priv *priv = container_of(hook, struct emd_charge_priv, hook);
    if (priv->hooked_psy)
        return 0;
    return power_supply_register_extension(psy, &emd_charge_ext,
                                           priv->dev, priv);
}
```

The extension struct declares the property list plus `get_property`/`set_property`/`property_is_writeable` callbacks. Standard tools (`tlp`, `auto-cpufreq`) find the properties via the existing BAT0 sysfs unchanged.

### WMI call (keyboard only)

`emd_wmi_call` wraps `wmidev_evaluate_method()` for `WMDA` cases 2 (status) and 3 (set zone). The keyboard is the only subsystem that uses WMI. `AE_AML_BUFFER_LIMIT` surfaces as `-EIO`; nothing falls back to EC for keyboard.

### LED multicolor

`mc->led_cdev.brightness` MUST be `1` (max_brightness) at init. The kernel's `multi_intensity_store` calls `led_set_brightness(cdev, cdev->brightness)` after caching new subled intensities. If the cached brightness were 0, every subsequent write would silently reduce to "off". See `emd_kbd_init_led` comment.

## Boot-Time Fan Fix

`emd_power_probe` calls `emd_fan_set_mode(pdev, EMD_FAN_AUTO)` after the initial PWMD read. EC's `TLID` register is undefined at first power-on; the BIOS leaves it at MAX; firmware idle is AUTO. Forcing AUTO eliminates the mismatch between firmware idle behaviour and the value visible through `fan_mode`.

## Removal Pattern

Keyboard driver: `priv->removing = true` in `remove`. All LED class devices are devm-managed; they unregister after `remove` returns. The driver intentionally does **not** touch hardware in `remove`; firmware holds the last configuration and there is no per-zone RGB readback path. `rmmod`/`insmod` does not stomp user colours.

## DMI Whitelist

`emd_dmi_table[]` and `ecwmi_dmi_table[]` are identical (one board today: Nimo Direct INC. / N161L). `force_load=1` skips the whitelist. **Do not** add `force_load=1` to a persistent config - add an explicit DMI entry for new vendors instead.

## Testing

### Build

```bash
# Production
cd /home/deck/control/emdoor-wmi
make KCFLAGS="-Wall -Wextra"

# Diagnostic
cd /home/deck/control/ecwmi
make KCFLAGS="-Wall -Wextra"
```

### Hardware smoke tests

```bash
# Power mode
echo balanced | sudo tee /sys/class/platform_profile/platform-profile-0/profile
cat /sys/class/platform_profile/platform-profile-0/profile

# Fan (find hwmonN first: ls /sys/class/hwmon/)
HWMON=/sys/class/hwmon/hwmonN
cat $HWMON/fan1_input
echo 1 | sudo tee $HWMON/fan_mode     # AUTO
echo 2 | sudo tee $HWMON/fan_mode     # MAX - fans should audibly spin up

# Power limits
echo 15000000 | sudo tee $HWMON/power1_cap   # 15 W PL1

# Battery charge
echo 80 | sudo tee /sys/class/power_supply/BAT0/charge_control_end_threshold
cat /sys/class/power_supply/BAT0/charge_control_start_threshold

# RGB
echo 255 0 0 | sudo tee /sys/class/leds/emdoor:multicolor:zone1/multi_intensity
echo wave | sudo tee /sys/class/leds/emdoor:rgb:mode/mode

# Kernel log
sudo dmesg -w | grep -E 'emdoor|EmdAcpi|ecwmi'
```

### Probe messages

| Message | Meaning |
| --- | --- |
| `loaded fixed power-mode method as EPWR` | SSDT accepted |
| `power mode via EPWR, current mode=N` | EPWR answers; N is what ECPM holds |
| `EmdAcpi power bound (fan=AUTO)` | Power subsystem up |
| `EmdAcpi charge control attached to BAT0` | Extension registered |
| `EmdAcpi keyboard backlight bound (type=4zone max=0 mode=always)` | Keyboard bound |
| No `ACPI BIOS Error` at probe | Confirmed: broken WMI methods not evaluated |

### Test zones (interactive)

```bash
sudo ./test_zones.sh
```

Walks each zone with a unique colour; press enter after identifying.

## Commit Format

Linux kernel conventions:

```
emdoor-wmi: <subsystem>: <one-line description>

<What changed and why. Reference EC register offsets if applicable.>

```

### Pre-commit checklist

- [ ] `make KCFLAGS="-Wall -Wextra"` builds clean (no new warnings) for both modules
- [ ] `modinfo` shows correct metadata
- [ ] No commented-out code blocks (`test_zones.sh` is the only intentional shell exception)
- [ ] Hardware smoke tests pass (Power, Fan, Battery, RGB, ecwmi if applicable)

## Anti-Patterns

| Don't | Why | Do |
| --- | --- | --- |
| Probe broken WMI methods | Generates `ACPI BIOS Error` every probe | Use EC IO for charge; only WMDA is well-formed. Power mode uses the EPWR overlay |
| Write EC PWMD (0x7C) to change power mode | `E004` ends with `PWMD = ECPM`, so it is an output; the write is cosmetic and gets overwritten | Call EPWR, which writes `ECPM` and runs `E004` |
| Pulse EC RAM 0x78 as "ECWR" | `ECWR` is in `ECMM` (SystemMemory), not EC RAM; nothing reads offset 0x78 | Don't. There is no EC-side power-limit refresh |
| Use a WMI GUID path as the primary sysfs target | Breaks userspace tools that look in `/sys/class/...` | Use hwmon / power_supply / platform_profile / led-class paths |
| Add `force_load=1` to persistent config | Whitelist exists for a reason | Add DMI entry for new vendors |
| Patch the BIOS | Out of scope | Load a fixed copy under a new name (`EPWR`), leave `WMCC` alone |
| Touch hardware in `remove` | Cannot recover state | Set `removing = true`, leave hardware alone |
| Set `mc->led_cdev.brightness = 0` at init | Subsequent writes become no-op | Use `brightness = 1`; comment why |
| Use the FACS all-zones selector (0x0F) | Re-arms LLBR channel, bleeds into side bars | Per-zone writes keep channels isolated |

## Quick Reference

```bash
# Build & install
make && sudo make install

# Load
sudo modprobe emdoor-wmi          # after install
sudo insmod emdoor-wmi.ko         # in-tree build

# Diagnostic companion
cd ../ecwmi && make && sudo insmod ecwmi.ko

# Tail kernel log
sudo dmesg -w | grep -E 'emdoor|EmdAcpi|ecwmi'

# Power mode
cat /sys/class/platform_profile/platform-profile-0/profile

# Fan + power limits
HWMON=/sys/class/hwmon/hwmonN
cat $HWMON/fan1_input
echo 1 | sudo tee $HWMON/fan_mode

# Battery
echo 80 | sudo tee /sys/class/power_supply/BAT0/charge_control_end_threshold

# Keyboard
echo wave | sudo tee /sys/class/leds/emdoor:rgb:mode/mode
echo 255 0 0 | sudo tee /sys/class/leds/emdoor:multicolor:zone1/multi_intensity

# Test zones
sudo ./test_zones.sh
```
