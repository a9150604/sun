create_clock -name sys_clk -period 8.000 [get_ports sys_clk_125m]
create_clock -name aux_clk -period 62.500 [get_ports aux_clk_16m]
# refclkp/n are dedicated SERDES reference inputs covered by IP constraints.
