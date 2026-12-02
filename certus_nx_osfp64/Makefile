SHELL := /bin/sh
BUILD := sim/build
CORE := third_party/picorv32.v rtl/osfp_uart.sv rtl/osfp_i2c.sv rtl/osfp_buffers.sv rtl/osfp_bank.sv rtl/osfp_soc.sv rtl/osfp_dma_target.sv
SOC_TESTS := tb_osfp_soc tb_fw_slots tb_dma_soc tb_host_control tb_fw_64

.PHONY: test test-i2c test-soc test-dma test-host firmware
test: test-i2c test-soc test-dma test-host

firmware:
	$(MAKE) -C firmware

test-i2c:
	sh sim/run_i2c.sh

test-soc: $(addprefix $(BUILD)/,$(addsuffix .vvp,$(SOC_TESTS)))
	@set -e; for bench in $^; do vvp "$$bench"; done

$(BUILD)/%.vvp: sim/%.sv sim/cmis_target.sv $(CORE)
	@mkdir -p $(BUILD)
	@iverilog -g2012 -s $* -o $@ $(CORE) sim/cmis_target.sv $< 2>$@.log || { cat $@.log; exit 1; }

test-dma:
	@mkdir -p $(BUILD)
	iverilog -g2012 -s tb_osfp_dma_target -o $(BUILD)/dma.vvp rtl/osfp_dma_target.sv sim/tb_osfp_dma_target.sv
	vvp $(BUILD)/dma.vvp

test-host:
	python3 -B sim/test_host_dma.py
