CC      ?= gcc
CFLAGS  := -std=c11 -Wall -Wextra -Werror -O2
TARGET  := fursoy_f2_ctl

.PHONY: all clean

all: $(TARGET)

$(TARGET): fursoy_f2_ctl.c fursoy_f2_regs.h
	$(CC) $(CFLAGS) -o $@ fursoy_f2_ctl.c

clean:
	rm -f $(TARGET)
