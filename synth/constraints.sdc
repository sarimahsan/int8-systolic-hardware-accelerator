# Baseline Synopsys Design Constraints (SDC) for int8-systolic `top`
# Target clock: 100 MHz (10.0 ns period) with 35% I/O delay budgets.

set clk_period 10.0
set io_delay   [expr {$clk_period * 0.35}]

create_clock -name clk -period $clk_period [get_ports clk]
set_clock_uncertainty 0.25 [get_clocks clk]

# Asynchronous active-low reset
set_false_path -from [get_ports rst_n]

# Input delays (35% of period)
set_input_delay -clock clk -max $io_delay [all_inputs]
set_input_delay -clock clk -min 0.5       [all_inputs]

# Output delays (35% of period)
set_output_delay -clock clk -max $io_delay [all_outputs]
set_output_delay -clock clk -min 0.5       [all_outputs]
