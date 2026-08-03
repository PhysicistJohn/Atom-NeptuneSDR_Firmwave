# Neptune / HAMGEEK P210 — findings summary

Unit `neptune-001`, extracted live on 2026-08-02. This is the readable summary;
`NEPTUNE_P210_REVERSE_ENGINEERING.md` alongside it is the detailed reference,
and `extracted/` holds the raw evidence.

Everything here was read from the running hardware or from a verified flash
image. Where something is inferred rather than measured, it says so.

---

## The five things that matter

**1. It is an XC7Z020 with a real AD9361.** Proven from silicon, not from model
strings: `SLCR PSS_IDCODE 0xF8000530 = 0x23727093` decodes to XC7Z020 rev 2, and
AD9361 register `0x037 = 0x0A` is ADI's AD9361 product identifier. Every model
string on the unit — `hw_model`, the device-tree `model`, even the vendor's own
`config.txt` header — claims "Z7010/AD9363". **All of them are wrong.** They are
inherited stock-PlutoSDR text. Do not use them as evidence for anything.

**2. The shipped bitstream already implements 2R2T.** Both the AXI ADC core at
`0x79020000` and the DDS core at `0x79024000` instantiate four channels. ADI's
`0xDEADDEAD` decode-miss marker begins exactly at channel 4, while channels 2
and 3 hold the same real reset defaults as 0 and 1 and are merely disabled
(`CHAN_CNTRL = 0`). **No bitstream rebuild is needed for 2×2.**

**3. The vendor firmware already contains a 2R2T device tree.** The FIT carries
three device trees; `fdt@3` ("Rev.C") has both `adi,2rx-2tx-mode-enable` and the
two-channel `adi,axi-ad9361-dds-6.00.a` DAC compatible. U-Boot also ships ADI's
official `mode=1r1t|2r2t` and `attr_name`/`attr_val` machinery, which rewrites
those exact properties with `fdt set` at boot. The capability is present and
supported; the only open question is how to make the unit select it.

**4. The host link, not the radio, is the bottleneck.** Sustained transfer is
~19.3 MB/s (154 Mbit/s) against the 245.8 MB/s needed to stream raw IQ at
61.44 MSPS — 12.7× short. Eight MiB of samples is 34 ms of RF. This is the
quantitative case for computing spectra on the board.

**5. Linux on this unit cannot read its own flash; U-Boot can.** The kernel's
`spi-nor` driver fails to initialise extended addressing on the 32 MiB
`w25q256` (`failed to read ear reg`) and silently continues. A full image is
obtainable **only** through DFU, which uses U-Boot's working SPI driver.

---

## Hardware identity

| fact | value | how established |
| --- | --- | --- |
| SoC | XC7Z020, rev 2 | `PSS_IDCODE 0x23727093` |
| PS version | 3 (production) | `devcfg MCTRL 0x30800100` |
| Radio | AD9361 | AD9361 reg `0x037 = 0x0A` |
| RF ports | 2 RX, 2 TX physical | observed on the board |
| DDR | 512 MiB, MT41K256M16 | `MemTotal`, `sys_ps7` window, XSA |
| CMA | 256 MiB at `0x0E400000` | dmesg |
| CPU | 2× Cortex-A9 @ 666.667 MHz | BogoMIPS 333.33 |
| QSPI | Winbond w25q256, 32 MiB | dmesg |
| Controls | 2-bit boot DIP, user button (MIO14), reset | board + device tree |
| LED | green, MIO15, heartbeat | device tree |

The product page's 766 MHz CPU and 1 GB DDR figures are both wrong for this unit.

### Address map

```
0x00000000-0x1FFFFFFF  System RAM (512 MiB)
0x41600000-0x4160FFFF  axi_i2c0 (+ adm1177 power monitor @0x5a)
0x43C00000             mwipcore -- IN THE DEVICE TREE BUT ABSENT FROM FABRIC
0x79020000-0x79025FFF  AXI AD9361 ADC core, version 10.3.0
0x79024000-0x79024FFF    └ DDS (DAC) core
0x7C400000-0x7C400FFF  RX DMAC, ID "DMAC" (0x444D4143), v4.4
0x7C420000-0x7C420FFF  TX DMAC, same ID, different config word
0x7C450000             FREE -- nothing decodes here (proposed FFT base)
```

`mwipcore@43c00000` is declared `mathworks,mwipcore-axi4lite-v1.00` but no
driver binds it, it is absent from `/proc/iomem`, and every read errors. It is
a vestigial node and does not correspond to anything in this bitstream.

---

## Flash architecture

```
mtd0  0x000000-0x100000  (1 MiB)   qspi-fsbl-uboot   FSBL + U-Boot only
mtd1  0x100000-0x120000  (128 KiB) qspi-uboot-env    erase block 0x10000
mtd2  0x120000-0x200000  (896 KiB) qspi-nvmfs        JFFS2, mounted rw
mtd3  0x200000-0x2000000 (30 MiB)  qspi-linux        FIT image
```

**The FPGA bitstream is inside the FIT, not BOOT.BIN.** That is why the 1 MiB
`mtd0` looked impossibly small for a 7020 design. The FIT (`magic = "ITB
PlutoSDR (ADALM-PLUTO)"`, 13,541,615 bytes of content in a 30 MiB partition)
contains:

| image | size | notes |
| --- | --- | --- |
| `fdt@1` | 22,612 | "zynq-pluto-sdr" — Rev.A |
| `fdt@2` | 22,688 | Rev.B — **the one currently used** |
| `fdt@3` | 24,483 | Rev.C — **has 2R2T enabled** |
| `fpga@1` | 2,357,804 | bitstream, load `0x0F000000` |
| `linux_kernel@1` | 4,464,304 | load/entry `0x00008000` |
| `ramdisk@1` | 6,645,860 | gzip |

Eleven configurations map these together; `config@0` → Rev.A, `config@8` →
Rev.C, the rest → Rev.B. **There are no hash nodes**, so a modified FIT needs no
integrity fix-ups.

---

## How this unit boots

From the U-Boot default environment recovered out of `boot.dfu`:

```
qspiboot = adi_hwref;
           test -n $PlutoRevA || gpio input 14 && ... run dfu_sf ;
           itest *f8000258 == 480003 && ... run dfu_sf ;
           itest *f8000258 == 480007 && ... run ramboot_verbose ;
           itest *f8000258 == 480006 && ... run qspiboot_verbose ;
           itest *f8000258 == 480002 && ... exit ;
           run read_sf && run adi_loadvals ;
           bootm ${fit_load_address}#${fit_config}
```

Load-bearing details:

- **`fit_config` selects the FIT configuration** and defaults to `config@0`.
  `adi_hwref` is a compiled-in command ("determine pluto/m2k hw revision") that
  runs first and sets the revision.
- **`gpio input 14` — the user button — enters DFU.** Holding it at power-on is
  the documented-in-code recovery path.
- `0xF8000258` is the SLCR reboot-status register. The low nibble is a reset
  *cause* written by `/usr/sbin/device_reboot`: 3 = DFU, 7 = RAM boot, 6 =
  verbose QSPI boot, 2 = halt in U-Boot.
- `adi_loadvals_pluto` implements ADI's official runtime device-tree edits:
  `mode=1r1t` strips `adi,2rx-2tx-mode-enable` and forces the AD9364 DAC
  compatible; `attr_name`/`attr_val` apply an arbitrary `fdt set` to the phy
  node, with `attr_val` constrained to `ad9361`/`ad9363a`/`ad9364`.
- `mode` already defaults to `2r2t`.

**Consequence:** several apparent "hangs" earlier in this session were the board
entering DFU, not crashing. Before `dfu_alt_info` existed in the environment
DFU could not enumerate, so it looked like a dead board. It always recovered on
a power cycle.

---

## Vendor firmware defects

### 1. `fw_setenv` is unsafe on this unit — change the environment only over DFU

**Rule: never run `fw_setenv`. Use DFU.**

The U-Boot environment is a single 128 KiB region holding **51 variables**,
including every ADI boot script (`adi_loadvals`, `adi_loadvals_pluto`,
`qspiboot`, `ramboot_verbose`, `dfu_sf`, `read_sf`). Linux cannot read it: the
`spi-nor` fault below truncates `mtd1` so `fw_printenv` exposes only ~14–19
variables and the rest reads as `0xFF`.

`fw_setenv` is a read-modify-write. It reads that truncated view, adds the
variable, and writes it back — **destroying the boot scripts**. The board then
fails to boot, because `bootcmd=run $modeboot` has no `modeboot` to run.

The vendor also ships `/etc/fw_env.config` with a mismatched erase size
(`0x20000` declared, `0x10000` actual). **This does not protect you.**
`fw_setenv` succeeds and corrupts the environment with either geometry; an
earlier revision of this document claimed otherwise and was wrong.

Symptoms of a corrupted environment: `fw_printenv | wc -l` well under 51 with a
freshly restored image, or a board that ran fine until the next power cycle
(the running system holds the pre-corruption copy in memory).

Recovery, about a minute:

```sh
# hold the USER BUTTON while applying power to enter DFU
dfu-util -a 3 -D uboot-env.dfu      # a known-good 128 KiB environment image
dfu-util -a 3 -U verify.dfu         # read back and compare hashes
dfu-util -a 0 -e                    # detach and boot
```

A valid image has a CRC-32 over the whole 128 KiB and 51 variables. Verify by
hash against a known-good copy, never by writing a test variable.

A guard is installed in `/mnt/jffs2/autorun.sh`: at boot it replaces
`/usr/sbin/fw_setenv` with a stub that refuses. Note `fw_setenv` ships as a
**symlink to `fw_printenv`**, so the guard replaces the symlink rather than
writing through it — writing through it would destroy `fw_printenv`, which is
read-only and genuinely useful.

### 2. SPI-NOR extended addressing fails — Linux misreads the flash

```
spi-nor spi1.0: failed to read ear reg
spi-nor spi1.0: w25q256 (32768 Kbytes)
```

Measured: `mtd0` reads back **100 % `0xFF`** and `mtd3` yields 3,748 non-`0xFF`
bytes out of 31 million — impossible, since the board boots from both. On-board
`md5sum` matches the transferred files exactly, so it is genuine misreading
rather than transfer corruption. `mtd1` and `mtd2` *do* read and write correctly
(the environment and the JFFS2 store both persist), so the fault is confined to
`mtd0` and `mtd3` and is not a simple 16 MiB boundary effect.

**Safety:** never flash an MTD-derived image back, and do not use the vendor
`pluto.frm` update path (`/etc/device_config` → `FIRMWARE=/mnt/msd/pluto.frm`),
because it writes `mtd3` through this same driver.

**The workaround is DFU**, which uses U-Boot's SPI driver and reads correctly —
verified by `boot.dfu` containing the Zynq boot header sync word `0xAA995566`
and the `XNLX` tag where Linux saw only erased flash.

---

## Verified flash backup

Read over DFU, stable across two independent reads:

| file | bytes | sha256 |
| --- | --- | --- |
| `boot.dfu` | 1048576 | `86c670b96d75d9bd79dd6fe0fd5c4e356e02333439785c2768418f4f25ef650f` |
| `firmware.dfu` | 31457280 | `4d2309ee30481aabc7e8ed8bf6852876ccc1b0f94ccd3cc0f302a157f2f14c78` |
| `spare.dfu` | 917504 | `03cdeacb6a286652f8b3a2e4a6d6a3f81d4952762eb12b1659338722c7ab4a5b` |
| `uboot-env.dfu` | 131072 | `bbd88e130b780dbdd5b898345e6c0e1f390f8dfe7862ceba1678b0002ccf4ba1` |
| `uboot-extra-env.dfu` | 4096 | `f47a8ec3e9aff2318d896942282ad4fe37d6391c82914f54a5da8a37de1300c6` |

Procedure: hold the user button at power-on to reach DFU, then
`dfu-util -a <n> -U <file>` for alt settings 0–4 (`boot`, `firmware`,
`uboot-extra-env`, `uboot-env`, `spare`). The 30 MiB image transfers in about
five seconds.

The large `.dfu` images are held outside this repository; the two small
environment images and the three decompiled device trees are in
`extracted/flash/`.

---

## Persistent access without a console

The rootfs is a ramdisk, so runtime changes evaporate — but the vendor ships a
JFFS2 store on `mtd2` mounted read-write at `/mnt/jffs2`, and two init scripts
consume it:

- `etc/init.d/S21misc` restores, when the md5 matches:
  `/mnt/jffs2/root/.ssh/authorized_keys` (+ `keys.md5`),
  `/mnt/jffs2/etc/{passwd,shadow,group}` (+ `password.md5`),
  `/mnt/jffs2/etc/dropbear/*` (+ `keys.md5`).
- `etc/init.d/S98autostart` sources `/mnt/jffs2/autorun.sh` on every boot.

Installed and verified across cold boots: an SSH public key appended to
`authorized_keys` with `keys.md5` regenerated. Result is passwordless key SSH
with no console intervention. This is the vendor's own mechanism, not a hack.

`autorun.sh` installs the `fw_setenv` guard described above. An earlier
version instead reapplied an `fw_env.config` "fix" on every boot, which armed the
hazard described above; it was removed.

Note this is also where the vendor's changed root password persists, which is
why the factory default no longer works.

---

## Measured limits

| quantity | value |
| --- | --- |
| Tuning | 46.875 MHz – 6 GHz |
| Sample rate | 2,083,333 – 61,440,000 Hz |
| RF bandwidth | 200 kHz – 56 MHz |
| Sample format | `le:S12/16>>0` (12 bits in a 16-bit slot) |
| LO resolution | ~2 Hz |
| Sustained host transfer | 19.3 MB/s (154 Mbit/s) |

`specs/p210-firmware-interface-v1.json` is contradicted on two points — RF
bandwidth reaches 56 MHz rather than 50, and tuning starts at 46.875 MHz rather
than 70 — while its `rx_channels`/`tx_channels` of 2 turn out to be correct.

---

## Experiments that failed, and why

Recorded because the negative results are load-bearing.

**Runtime 2R2T via debugfs.** Writing `1` to
`/sys/kernel/debug/iio/iio:device1/adi,2rx-2tx-mode-enable` then `initialize`
genuinely reconfigured the chip — registers `0x002`/`0x003` moved from
`0x4C`/`0x5C` to `0xCC`/`0xDC`, enabling both channels. But calibration timed
out, the receiver went deaf, and the AXI core still exposed two channels; an
unbind/rebind of `cf_axi_adc` re-probed as `AD9364` again, because channel count
comes from the converter's `chip_info`, fixed when the **phy** probes from the
device tree. A power cycle was required to restore the capture path.
**2R2T must come from the device tree at boot.**

**Forcing `fit_config=config@8`.** Setting the FIT configuration to the Rev.C
one (which has the 2R2T device tree) left the board not booting. In hindsight
`adi_loadvals_pluto` gates its Rev.C behaviour on `model` matching the Rev.C
string, and `adi_hwref` runs before the boot decision and sets the revision from
detected hardware — so forcing the configuration behind that detection produces
an inconsistent state. The supported route is `attr_name`/`attr_val` and `mode`,
letting the vendor logic apply them, rather than overriding the configuration.

**SD boot.** Attempted with the community `p210-sd-boot` bundle on both 32 GB
and 16 GB cards, with a patched device tree and a self-announcing image. Never
booted. The bundle's provenance was never verified against this board (it ships
a `u-boot-zed.elf`), and without console output the failure point is unknown.
Now moot: DFU provides both flash access and recovery.

**The "UART USB" connector never enumerated** anything on the host, with a
known-good data cable. Either its bridge chip is unpopulated, or it is wired to
the Zynq's second USB controller `usb@e0003000`, which the device tree marks
`status = "disabled"`. Unresolved, and no longer on the critical path.

---

## Proposed next steps

Ordered by value per unit of risk. Everything below is now cheap to attempt
because DFU gives a verified one-minute recovery from any state.

### 1. Work out what `adi_hwref` keys off  (no hardware risk)

This is the gate on 2×2. `adi_hwref` is a compiled-in U-Boot command that
determines the board revision and overrides `fit_config` — proven by setting
`fit_config=config@8` and still booting the Rev.B tree. If it can be made to
report Rev.C, the vendor's own `fdt@3` gives full 2R2T with no patching at all.

Disassemble it in `boot.dfu`. It is ARM, and the surrounding strings
(`determine pluto/m2k hw revision`, `PlutoRevA`) locate it. Look for what it
reads: an I2C EEPROM, a GPIO strap, or an environment variable such as
`PlutoRevA`. If it is an environment variable, this becomes a one-line DFU
change.

### 2. Try the `attr_name` hook properly  (low risk, DFU-reversible)

`adi_loadvals_pluto` applies `fdt set <phy-node> ${attr_name} ${attr_val}`
**ungated by revision**, and `attr_val` passes validation when set to
`ad9361`. Since the kernel tests only property *presence*, that should add
`adi,2rx-2tx-mode-enable` to the Rev.B tree.

This was attempted once and the board did not return, but the environment was
being corrupted by `fw_setenv` at the time, so the hook itself is **untested
rather than disproven**. Retry by writing the environment over DFU.

Expected outcome is partial: RX gains two channels, TX stays single, because
the only U-Boot hook touching the DAC compatible sets it the wrong way. Useful,
not complete — which is why step 1 outranks it.

### 3. Validate 2×2 end to end

Once either route lands: `cf-ad9361-lpc` should expose `voltage0..3`,
`CHAN_CNTRL` at `0x480`/`0x4C0` should go non-zero, and two genuinely
independent receive streams should be capturable. Both RX ports have antennas
fitted. Do not accept four enumerated IIO channels as proof on their own.

### 4. Build a modified FIT  (now safe)

The FIT has **no hash nodes**, so images can be replaced without integrity
fix-ups, and `dfu-util -a 1 -D` writes the whole firmware partition through
U-Boot's working SPI driver. With a verified backup in hand this is reversible.
That opens up a corrected device tree, a patched kernel, or a rebuilt rootfs
with the SSH key baked in.

Fix the `spi-nor` driver here too: the kernel `.config` is captured in
`extracted/kernel-config.txt`, and correcting extended addressing for the
`w25q256` would remove the root cause behind most of this document.

### 5. The FFT block

`0x7C450000` decodes to nothing and is free. The HDL project to build from is
named in the vendor diagnostic: `dev_prj_2018_r1-1854-g1978d-dirty`. Needs
Vivado, which is not on the current host. Note the measured host ceiling —
19.3 MB/s against 245.8 MB/s for real-time — is the reason this block exists.

### Not worth pursuing

- **SD boot.** Never booted across two cards; the community bundle's fit to this
  board was never established. DFU supersedes it for both flash access and
  recovery.
- **The "UART USB" connector.** Never enumerated with a known-good cable. Either
  its bridge is unpopulated or it is wired to `usb@e0003000`, which the device
  tree marks disabled. No longer on the critical path.

### Standing rules for this unit

1. Never run `fw_setenv`. Change the environment over DFU.
2. Treat every Linux-side flash read as truncated until proven otherwise.
3. Verify a guard by inspecting it, never by triggering the hazard.
4. Software reboots frequently land in DFU (`gpio input 14`); that is recovery,
   not a crash.

---

## Open items

- **Selecting the Rev.C device tree cleanly.** The capability is present in the
  shipped firmware; the mechanism is `attr_name`/`attr_val`/`mode` plus whatever
  `adi_hwref` keys off. Disassembling `adi_hwref` in `boot.dfu` would settle it.
- **Validating 2×2 end to end** — four IIO channels, `CHAN_CNTRL` non-zero at
  `0x480`/`0x4C0`, and two genuinely independent receive streams.
- **RF calibration.** Nothing is calibrated; all power figures are
  dBFS-relative. `hw_serial` is empty and `/proc/cpuinfo` Serial is all zeros,
  so no per-unit factory calibration data was found.
- **An FFT block at `0x7C450000`**, which decodes to nothing today. The HDL
  project to build from is named in the vendor diagnostic:
  `dev_prj_2018_r1-1854-g1978d-dirty`.

## Recovery procedure

If the unit will not boot: **hold the user button while applying power** to
enter DFU, then restore with `dfu-util -a <n> -D <file>` from the verified
images above. `uboot-env.dfu` alone reverts any environment change.


---

## 14. Later findings — the FIT is the right lever

Recorded after the sections above, and they supersede parts of §13.

**2×2 was achieved and measured.** Patching `fdt@2` inside the FIT and writing it
with `dfu-util -a 1` produced, from the board's own diagnostic report:

```
adi,2rx-2tx-mode-enable value: 1
cf-ad9361-lpc: 4 channels found
    voltage0..voltage3   (input, le:S12/16>>0)
probed DDS AD9361
```

Four receive channels and the two-channel DAC driver. This confirms §1: the
fabric had four ADC and four DAC channels all along.

**The FIT is the correct mechanism, not the environment.** Six attempts to reach
2×2 through the U-Boot environment all failed — `fit_config` is overwritten by
`adi_hwref` from an XADC strap, `attr_name`/`attr_val` never applied, and
`fdt set` cannot *create* a property in a full FDT blob (it can only modify an
existing one, which is why the DAC `compatible` edit worked and the boolean did
not). Patching the device tree that is *already selected* sidesteps all of it.
The FIT has no hash nodes, so a rebuilt image needs no integrity fix-ups.

**`dfu_sf` silently runs `env save` after every `alt=1` write.** So a firmware
write also rewrites the environment from whatever U-Boot holds in memory. Any
experiment that changes both the FIT and the environment is therefore
uncontrolled — a mistake made repeatedly here. Change one at a time.

**`fw_printenv` output is fabricated.** The truncated `mtd1` read fails its CRC
check and the tool falls back to compiled-in defaults, which is why it reports
`bootcmd=bootp; ... root=/dev/nfs` (stock upstream U-Boot, unrelated to this
board) and variables such as `ipaddr_eth` that do **not** exist in the real
51-variable environment. Never treat its output as board state.

**`ipaddr_eth` is absent from the real environment**, and `S40network` has no
fallback for it, so `eth0` can come up unconfigured after an environment rewrite.
The durable fix is a static address from `/mnt/jffs2/autorun.sh`, which does not
depend on the flash environment at all.

**Recovery held throughout.** Every bad image dropped the board into DFU via the
`|| run dfu_sf` fallback, and restoring the pristine `firmware.dfu` plus
`uboot-env.dfu` returned it to a byte-exact vendor baseline that boots with
networking. `mtd0` was never written.

## 15. Vivado is usable on this Mac

Vivado 2026.1 runs in an aarch64 Lima VM under Rosetta. The `std::stoi` crash
that previously suggested a native x86 host is required affects **non-project
mode only** — it reproduces on a two-line multiplier, and synthesis always
completes before the throw. Using `launch_runs` + `open_run` avoids it, and the
pipelined FFT engine reproduces exactly: 38 RAMB36, 4 DSP48E1, 368 FF,
WNS -4.319 ns at 5 ns. See `Atom-NeptuneSDR-Twin/cosim/operator-rtl/synth/RESULTS.md`.
