create_clock -name e_rxc -period 40.000 [get_ports E_RXC]
create_clock -name e_txc -period 40.000 [get_ports E_TXC]
create_clock -name gclk1 -period 20.000 [get_ports FPGA_GCLK1]
derive_clock_uncertainty
set_clock_groups -asynchronous -group {e_rxc} -group {e_txc}

# MII RX: PHY guarantees 10ns setup / 10ns hold around E_RXC rising edge
set_input_delay -clock e_rxc -max 30.0 [get_ports {E_RXD[*] E_RXDV E_RXER}]
set_input_delay -clock e_rxc -min 10.0 [get_ports {E_RXD[*] E_RXDV E_RXER}]

# MII TX: PHY needs 15ns setup / 0ns hold at its E_TXC rising edge
set_output_delay -clock e_txc -max 15.0 [get_ports {E_TXD[*] E_TXEN}]
set_output_delay -clock e_txc -min 0.0  [get_ports {E_TXD[*] E_TXEN}]

# The active-low mechanical key is intentionally asynchronous. Its only
# fanout is the async-clear input of rst_sync_rx[2:0] and rst_sync_tx[2:0];
# reset release is synchronized independently in each MII clock domain.
set_false_path -from [get_ports rst] \
               -to [get_registers {rst_sync_rx[*] rst_sync_tx[*]}]

# These outputs are not sampled by a synchronous external interface.
# E_RESET is tied high, LEDs are human-visible status, and seg/seg_sel are
# tied inactive in the validated HAS_SEG=0 configurations. Revisit the display
# constraints if HAS_SEG is enabled and a synchronous display interface is used.
set_false_path -to [get_ports {E_RESET led[*] seg[*] seg_sel[*]}]
