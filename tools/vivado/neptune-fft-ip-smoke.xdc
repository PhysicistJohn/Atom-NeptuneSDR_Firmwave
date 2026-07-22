# SPDX-License-Identifier: MIT
# The generated FFT OOC constraint owns the 100 MHz clock definition. This
# source-owned constraint supplies the placement-independent OOC clock root
# hint without defining a competing clock.
set_property HD.CLK_SRC BUFGCTRL_X0Y0 [get_ports aclk]
