CROSS ?= riscv64-unknown-elf-
CFLAGS := -march=rv32i_zicsr -mabi=ilp32 -Os -g0 -ffreestanding -fno-builtin -fno-pic -msmall-data-limit=0 -mno-relax -Wall -Wextra -Werror
.PHONY: all clean
all: firmware.hex
build/firmware.elf: start.S main.c memory.ld
	mkdir -p build
	$(CROSS)gcc $(CFLAGS) -nostdlib -Wl,--build-id=none,-T,memory.ld,-Map,build/firmware.map -o $@ start.S main.c -lgcc
build/firmware.bin: build/firmware.elf
	$(CROSS)objcopy -O binary $< $@
firmware.hex: build/firmware.bin bin2hex.py
	python3 bin2hex.py $< $@
clean:
	rm -rf build
