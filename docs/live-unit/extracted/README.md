# Live-unit extraction — neptune-001, 2026-08-02

Read from the running HAMGEEK P210 at `ip:10.0.0.250` over key-based SSH.
Nothing was written to the board's flash to produce any of this.

See [`docs/live-unit/NEPTUNE_P210_REVERSE_ENGINEERING.md`](../NEPTUNE_P210_REVERSE_ENGINEERING.md).

| file | contents |
| --- | --- |
| `board.dtb` / `board.dts` | live device tree from `/sys/firmware/fdt`, and decompiled |
| `regdump.txt` | AXI ADC/DDS/DMAC register dumps via busybox `devmem` |
| `ad9361_regs.txt` | complete AD9361 SPI space, 1024 registers |
| `clk_summary.txt` | full clock tree from debugfs |
| `gpio.txt`, `pinctrl.txt` | GPIO and pin-mux state |
| `uboot-env.txt` | U-Boot environment |
| `iomem.txt` | physical address map |
| `kernel-config.txt` | vendor kernel `.config` from `/proc/config.gz` |
| `dmesg.txt`, `regmaps.txt` | boot log and regmap debugfs |
| `vendor-diagnostic-report.txt` | the vendor's own diagnostic dump |

**Deliberately absent: MTD partition dumps.** The unit's SPI-NOR driver fails to
initialise extended addressing on its 32 MiB w25q256 (`failed to read ear reg`),
so MTD reads are misaddressed and MTD writes are unsafe. Any dump taken that way
must never be flashed back.

The vendor rootfs tarball (6.6 MB) is held outside the repository.
