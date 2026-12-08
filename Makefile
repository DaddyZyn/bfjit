NASM    := nasm
LD      := ld
NASMFLAGS := -f elf64 -O2
LDFLAGS := -e _start -s --build-id=none

BUILD   := build
BIN     := $(BUILD)/bfjit
OBJS    := $(BUILD)/main.o $(BUILD)/jit.o $(BUILD)/io.o $(BUILD)/os_linux.o

.PHONY: all clean

all: $(BIN)

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/%.o: src/%.asm | $(BUILD)
	$(NASM) $(NASMFLAGS) $< -o $@

$(BIN): $(OBJS)
	$(LD) $(LDFLAGS) $(OBJS) -o $@

clean:
	rm -rf $(BUILD)
