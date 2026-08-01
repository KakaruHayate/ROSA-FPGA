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
