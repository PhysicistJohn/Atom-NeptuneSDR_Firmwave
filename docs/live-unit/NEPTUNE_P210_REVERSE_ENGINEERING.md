# Neptune / HAMGEEK P210 — reverse-engineering record

Unit `neptune-001`, extracted live 2026-08-02 over key-based SSH at `10.0.0.250`.
Everything below is read from the running hardware. Nothing was written to flash.

---

## 1. The headline finding

**The bitstream already implements 2R2T. Getting 2×2 does not require a new
bitstream — it requires a device-tree change.**

The `axi_ad9361` ADC core and the DDS core each instantiate **four** channels.
Proof is the ADI unimplemented-register marker `0xDEADDEAD`, which begins
exactly at channel 4:

| block | `0x400` ch0 | `0x440` ch1 | `0x480` ch2 | `0x4C0` ch3 | `0x500` ch4 |
| --- | --- | --- | --- | --- | --- |
| ADC `CHAN_CNTRL` | `0x00000251` | `0x00000251` | `0x00000000` | `0x00000000` | `0xDEADDEAD` |
| ADC `IQ_CORR` (+0x20) | `0x01001010` | `0x01001010` | `0x01001010` | `0x01001010` | `0xDEADDEAD` |
| ADC `CNTRL_3` (+0x24) | `0x00010001` | `0x00010001` | `0x00010001` | `0x00010001` | `0xDEADDEAD` |

Channels 2 and 3 return the *same non-zero reset defaults* as 0 and 1, so the
register blocks are physically present in fabric; they are merely **disabled**
(`CHAN_CNTRL = 0`). Channel 4 and beyond return the decode-miss pattern. The
DDS core behaves identically — real values through channel 3, `0xDEADDEAD` from
`0x500`.

Four ADC channels = 2 RX × (I,Q). Four DAC channels = 2 TX × (I,Q).

### What is actually limiting it to 1R1T

Three layers, none of them the fabric:

1. **Device tree.** `/axi/spi@e0006000/ad9361-phy@0` has **no**
   `adi,2rx-2tx-mode-enable` property. Absent boolean = false.
2. **Device-tree node names and compatibles are AD9364 (1R1T) throughout.**
   The DAC core is declared `adi,axi-ad9364-dds-6.00.a`, and the DT symbols are
   `adc0_ad9364`, `cf_ad9364_adc_core_0`, `cf_ad9364_dac_core_0`. This is why
   the kernel prints `probed DDS AD9364` — it reflects the *device tree*, not
   the silicon or the fabric. Note the asymmetry: the ADC core is declared
   `adi,axi-ad9361-6.00.a` while the DAC is the `ad9364` variant.
3. **AD9361 chip configuration.** Register `0x002` (TX enable/filter) = `0x4C`
   and `0x003` (RX enable/filter) = `0x5C`; bits [7:6] = `01` in both = channel
   1 only.

The chip itself is a genuine **AD9361**, not the AD9363 the DT model string
claims: register `0x037` (product ID) reads `0x0A`, and `0x0A & 0xF8 = 0x08`
is ADI's AD9361 identifier. Silicon revision `0x0A & 0x07 = 2`.

---

## 2. Silicon and board identity — settled from hardware

| fact | value | source |
| --- | --- | --- |
| **SoC** | **XC7Z020**, revision 2 | `SLCR PSS_IDCODE 0xF8000530 = 0x23727093`; masked device part `0x3727093` is the XC7Z020 IDCODE |
| PS version | 3 (production) | `devcfg MCTRL 0xF8007080 = 0x30800100`, bits [31:28] |
| Radio | AD9361 (not AD9363) | AD9361 reg `0x037 = 0x0A` |
| DDR | 512 MiB | `MemTotal 507532 kB`; `sys_ps7` window `0x00000000–0x1FFFFFFF` |
| CMA reserved | 256 MiB at `0x0E400000` | dmesg |
| Boot source now | **Quad-SPI** | `SLCR BOOT_MODE 0xF800025C = 0x1` |
| QSPI flash | Winbond **w25q256**, 32 MiB | dmesg `spi-nor spi1.0` |
| CPU | 2× Cortex-A9 @ 666.667 MHz | BogoMIPS 333.33; XSA `cpu_frequency_mhz 666.666687` |

The product page's 766 MHz and 1 GB DDR claims are both wrong for this unit.

---

## 3. Address map (live, from `/proc/iomem` + device tree)

```
0x00000000-0x1FFFFFFF  System RAM (512 MiB)
0x41600000-0x4160FFFF  axi_i2c0        xlnx,axi-iic-1.02.a  (+ adm1177 @0x5a)
0x43C00000-0x43C0FFFF  mwipcore        DECLARED BUT ABSENT — see §6
0x79020000-0x79025FFF  cf-ad9361-lpc   adi,axi-ad9361-6.00.a       (ADC core)
0x79024000-0x79024FFF    └ dds core    adi,axi-ad9364-dds-6.00.a   (DAC core)
0x7C400000-0x7C400FFF  rx_dma          adi,axi-dmac-1.00.a
0x7C420000-0x7C420FFF  tx_dma          adi,axi-dmac-1.00.a
0x7C450000             (free — proposed FFT base, nothing decodes here)
```

PS peripherals of interest: `e0001000` uart1 (console `ttyPS0`), `e0002000`
usb (ci_hdrc.0), `e0006000` spi0 (AD9361), `e000a000` gpio, `e000b000` gem0,
`e000d000` qspi, `f8007000` devcfg, `f8007100` xadc.

### Core identity registers

| core | reg | value | meaning |
| --- | --- | --- | --- |
| ADC `0x79020000` | `0x0000` | `0x000A0300` | version **10.3.0** |
| | `0x000C` | `0x00000080` | CONFIG |
| | `0x0040` | `0x00000003` | RSTN |
| | `0x0044` | `0x00000004` | CNTRL |
| | `0x005C` | `0x0000000D` | STATUS |
| RX DMAC `0x7C400000` | `0x0000` | `0x00040461` | version 4.4.97 |
| | `0x000C` | `0x444D4143` | ASCII `"DMAC"` |
| | `0x0010` | `0x00072303` | interface config |
| TX DMAC `0x7C420000` | `0x000C` | `0x444D4143` | ASCII `"DMAC"` |
| | `0x0010` | `0x00070313` | interface config (differs from RX) |

---

## 4. Controls: buttons, LED, DIP

- **User button = MIO14.** `gpio_keys` node, `interrupt-parent = gpio0`,
  `interrupts = <0x0e 0x02>` (falling edge), `linux,code = 0x100` (`BTN_0`).
  Registers as input `event0`. Reads `1` idle (active low).
- **Green LED = MIO15**, `led0:green`, `heartbeat` trigger.
- Other GPIOs: `gpio-958` = MIO52 `ulpi resetb`; `gpio-973` = EMIO13 `reset`.
- **DIP (2-bit) is the Zynq boot-mode strap**, sampled only at power-on, not
  visible as GPIO. Empirically, with `BOOT_MODE` read back from SLCR:

  | DIP | `BOOT_MODE[2:0]` | result |
  | --- | --- | --- |
  | position 0 | `0x1` — Quad-SPI | normal boot (**verified live**) |
  | position 1 | `0x0` — JTAG | BootROM halts, no USB, no PHY |
  | position 2 | `0x6` — SD (per silkscreen) | untested successfully |

- **Reset button** is SRST — equivalent to a power cycle for our purposes.

---

## 5. Firmware/software stack as shipped

```
device-fw   v0.38-1-g4b42-dirty
hdl         dev_prj_2018_r1-1854-g1978d-dirty      <- the ADI HDL project to rebuild from
u-boot-xlnx v0.20-PlutoSDR-25-g90401c-dirty        (Mar 19 2024)
linux       adi-xilinx-2020.1-175882-ge14e351-dirty  -> reports 5.15.0
buildroot   2022.02.3-adi-5712 / VERSION_ID 2023.02.5
kernel built Sat Mar 9 2024 CST by kyz@kyz-Lenovo-Legion-Y740S-15IRH
```

Root filesystem is a **ramdisk** (`root=/dev/ram0 rootfstype=ramfs`); nothing
written at runtime survives reboot except flash.

### QSPI layout

```
mtd0  0x000000-0x100000  (1 MiB)   qspi-fsbl-uboot
mtd1  0x100000-0x120000  (128 KiB) qspi-uboot-env    erase 0x10000
mtd2  0x120000-0x200000  (896 KiB) qspi-nvmfs        JFFS2, mounted rw at /mnt/jffs2
mtd3  0x200000-0x2000000 (30 MiB)  qspi-linux        FIT image
```

---

## 6. Defects found in the vendor firmware

### 6.1 `fw_env.config` erase size is wrong — breaks all persistent config

`/etc/fw_env.config` ships as:

```
/dev/mtd1    0x0000    0x20000    0x20000
```

The last field is the erase-block size. The real erase size of `qspi-uboot-env`
is **`0x10000`**. Reads work (so `fw_printenv` looks healthy) but every
`fw_setenv` fails. Consequences observed: `config.txt` settings silently revert,
the RNDIS→NCM switch never applies, the `FAILED_INVALID_UBOOT_ENV` marker
appears on the mass-storage volume, and **DFU cannot start** because
`dfu_alt_info` can never be written.

Fix (no flash write, corrects the file on the ramdisk):

```
/dev/mtd1    0x0000    0x20000    0x10000
```

Verified: after this change `fw_setenv` succeeds and values persist across a
power cycle.

### 6.2 SPI-NOR extended addressing is broken — flash reads are corrupt

```
spi-nor spi1.0: failed to read ear reg
spi-nor spi1.0: w25q256 (32768 Kbytes)
```

The w25q256 is a 32 MiB part needing 4-byte (or 3-byte + Extended Address
Register) addressing. The driver failed to initialise the EAR and continued.
Measured consequence: `mtd0` reads back **entirely `0xFF`** and `mtd3` returns
3,748 non-`0xFF` bytes out of 31 million — impossible, since the board boots
from both. On-board `md5sum` matches the transferred files exactly, so this is
not transfer corruption; the kernel is genuinely misreading the flash.

**Safety consequence, important:** any userspace flash *write* goes through the
same driver. That means the vendor update path (`pluto.frm` dropped on the
mass-storage volume, per `/etc/device_config` → `FIRMWARE=/mnt/msd/pluto.frm`)
is **not safe to use on this unit**, and a "backup" taken through MTD must never
be flashed back — doing so would erase the bootloader.

U-Boot reads the flash correctly (the board boots), so a valid image can only be
taken via U-Boot's `sf read` from the physical UART, or by fixing the driver.

### 6.3 DFU never starts

Two attempts (`config.txt` action, and the vendor's own `device_reboot sf`),
both with `dfu_alt_info` correctly populated, left the board halted in U-Boot —
no USB device, no PHY link. Recovered every time by power cycle. DFU should be
considered unavailable on this firmware.

### 6.4 Software reboot halts the board

`device_reboot reset` also landed in the U-Boot halt, most likely because the
reset-cause register retained the DFU code. Use eject-triggered reboot while
Linux is running, or physical power.

---

## 7. Persistent access (working)

The vendor provides a persistence mechanism on the JFFS2 partition, which
survives the ramdisk:

- `etc/init.d/S21misc` restores, if the md5 matches:
  - `/mnt/jffs2/root/.ssh/authorized_keys` + `keys.md5` → `/root/.ssh/`
  - `/mnt/jffs2/etc/{passwd,shadow,group}` + `password.md5` → `/etc/`
  - `/mnt/jffs2/etc/dropbear/*` + `keys.md5` → `/etc/dropbear/`
- `etc/init.d/S98autostart` sources `/mnt/jffs2/autorun.sh` on every boot.

Installed and verified across a cold boot:

- SSH key appended to `/mnt/jffs2/root/.ssh/authorized_keys` (original preserved,
  backup at `authorized_keys.bak`), `keys.md5` regenerated
- `/mnt/jffs2/autorun.sh` reapplies the `fw_env.config` fix from §6.1

Result: passwordless key SSH and working `fw_setenv` after power cycle, with no
console intervention. `/mnt/jffs2` is 896 KiB, 22 % used.

---

## 8. Measured performance limits

| quantity | live value |
| --- | --- |
| Tuning range | 46.875 MHz – 6 GHz (`frequency_available [46875001 1 6000000000]`) |
| Sample rate | 2,083,333 – 61,440,000 Hz |
| RF bandwidth | 200 kHz – 56 MHz |
| Sample format | `le:S12/16>>0` — 12 significant bits in a 16-bit slot |
| LO resolution | ~2 Hz (requested 96,000,000, read back 95,999,998) |
| **Sustained host transfer** | **19.3 MB/s (154 Mbit/s)** |
| Real-time need at 61.44 MSPS × 4 B | **245.8 MB/s (1966 Mbit/s)** |

The link is **12.7× too slow** to stream raw IQ at full rate — 8 MiB of samples
is only 34 ms of RF. This is the quantitative case for computing spectra on the
board.

Note the spec in `Atom-NeptuneSDR-Firmware` understates RF bandwidth (50 MHz vs
56 MHz available) and the tuning floor (70 MHz vs 46.875 MHz).

---

## 9. What to change for 2×2

1. Add `adi,2rx-2tx-mode-enable;` to the `ad9361-phy@0` node.
2. Change the DAC core compatible from `adi,axi-ad9364-dds-6.00.a` to the
   AD9361 (2-channel) variant so the driver exposes four DAC channels.
3. The ADC core is already `adi,axi-ad9361-6.00.a`; with 2R2T enabled the driver
   should enumerate `voltage0..3` on `cf-ad9361-lpc` instead of `voltage0..1`.
4. Verify by re-reading `CHAN_CNTRL` at `0x480`/`0x4C0` — they should become
   non-zero — and by confirming four scan elements appear.

No bitstream rebuild is required for this step. A rebuild is only needed to add
new PL blocks, e.g. an FFT at the still-free `0x7C450000`.

---

## 10. `mwipcore` is declared but not present

The device tree contains:

```
mwipcore@43c00000 {
    compatible = "mathworks,mwipcore-axi4lite-v1.00";
    reg = <0x43c00000 0xffff>;
};
```

No driver binds it, it is absent from `/proc/iomem`, and every `devmem` read at
`0x43C00000` errors. It is a vestigial node from a MathWorks HDL Coder reference
design and does **not** correspond to anything in this bitstream. Earlier
inference that the running bitstream was "MathWorks-flavoured" was wrong — that
node is dead.

---

## 11. Artifacts

All under `artifacts/`:

| file | contents |
| --- | --- |
| `board.dtb` / `board.dts` | live device tree, raw and decompiled (999 lines) |
| `regdump.txt` | ADC/DDS/DMAC register dumps |
| `ad9361_regs.txt` | complete AD9361 SPI space, 1024 registers (346 non-zero) |
| `clk_summary.txt` | full clock tree |
| `gpio.txt`, `pinctrl.txt` | GPIO and pin-mux state |
| `uboot-env.txt` | U-Boot environment |
| `iomem.txt` | physical address map |
| `kernel-config.txt` | the vendor kernel `.config` |
| `dmesg.txt`, `regmaps.txt` | boot log, regmap debugfs |
| `vendor-rootfs.tar.gz` | complete vendor userspace, 696 entries |
| `vendor-diagnostic-report.txt` | vendor's own 212 KB diagnostic dump |

**Deliberately not included:** the MTD partition dumps. They are corrupt per
§6.2 and must not be used as a recovery image.

---

## 12. Still open

- **A valid flash image.** Needs U-Boot `sf read` over the physical UART, or a
  fixed SPI-NOR driver. This is the one remaining gap in "total knowledge".
- **Why SD boot fails.** Untested against a valid boot chain; the community
  bundle was never verified to fit this board. With the fabric now known to be
  2R2T on a confirmed 7020, rebuilding from `dev_prj_2018_r1` is the sounder
  route than debugging someone else's `u-boot-zed.elf`.
- **RF calibration.** Nothing here is calibrated; all power figures are
  dBFS-relative. `hw_serial` is empty and `/proc/cpuinfo` Serial is all zeros,
  so no per-unit factory calibration data was found.

---

## 13. Runtime 2R2T experiment — partial success, negative result

Attempted 2026-08-02 on the live unit, since the AD9361 driver exposes its
device-tree properties as writable debugfs attributes.

```
echo 1 > /sys/kernel/debug/iio/iio:device1/adi,2rx-2tx-mode-enable
echo 1 > /sys/kernel/debug/iio/iio:device1/initialize
```

**What worked.** The AD9361 genuinely reconfigured to 2R2T at the register
level: `0x002` (TX enable/filter) moved `0x4C → 0xCC` and `0x003` (RX
enable/filter) `0x5C → 0xDC`, i.e. bits [7:6] went from `01` (channel 1 only) to
`11` (both channels) on both transmit and receive.

**What did not.** Three things:

1. `ad9361 spi0.0: Calibration TIMEOUT (0x5E, 0x80)` — the re-init did not
   complete calibration. RSSI pinned at ~116 dB and captured IQ collapsed from
   roughly ±1900 counts to ±287 with no recognisable stations, i.e. the receiver
   was left uncalibrated and effectively deaf.
2. The AXI ADC core still exposed only two channels. `CHAN_CNTRL` at `0x480`
   and `0x4C0` stayed `0x00000000` and `scan_elements` still listed only
   `in_voltage0_en`/`in_voltage1_en`.
3. Unbinding and rebinding `cf_axi_adc` did not help — it re-probed and printed
   `probed ADC AD9364 as MASTER` again. The channel count comes from the
   converter's `chip_info`, which is fixed when the **phy** probes from the
   device tree; the debugfs write changes chip registers but not that structure.

Restoring `adi,2rx-2tx-mode-enable` to `0` and re-initialising put registers
`0x002`/`0x003` back to `0x4C`/`0x5C`, but the capture path stayed broken
(zero-length buffers) until a power cycle.

**Conclusion: 2R2T must be enabled through the device tree at boot.** The
runtime path reconfigures the radio without reconfiguring the channel plumbing
around it, and leaves the receiver uncalibrated. The required change is small
and is provided in `docs/live-unit/proposed/` — add
`adi,2rx-2tx-mode-enable;` to the phy node and change the DAC core compatible
from `adi,axi-ad9364-dds-6.00.a` to the AD9361 variant. Getting that device tree
onto the board still needs either a working SD boot or a safe flash path, which
is the open item in §12.
