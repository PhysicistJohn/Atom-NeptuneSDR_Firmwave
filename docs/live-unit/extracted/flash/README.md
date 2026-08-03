# Flash-derived artifacts

Read over DFU (U-Boot's SPI driver), which is the only path that reads this
unit's flash correctly — see `../../FINDINGS.md`.

| file | source |
| --- | --- |
| `uboot-env.dfu` | DFU alt=3, the live U-Boot environment partition |
| `uboot-extra-env.dfu` | DFU alt=2 |
| `fdt1.dts` | FIT `/images/fdt@1` — PlutoSDR Rev.A device tree |
| `fdt2.dts` | FIT `/images/fdt@2` — Rev.B, the one this unit currently boots |
| `fdt3.dts` | FIT `/images/fdt@3` — Rev.C, **has 2R2T enabled** |

The full `boot.dfu` (1 MiB), `firmware.dfu` (30 MiB) and `spare.dfu` images are
kept outside the repository; their sha256 sums are recorded in `FINDINGS.md` so
any copy can be verified.
