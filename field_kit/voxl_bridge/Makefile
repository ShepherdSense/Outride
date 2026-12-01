# voxl-outride-bridge Makefile
#
# BOARD BUILD (voxl-cross image — the only supported route):
#   make            # cross-compiles voxl-outride-bridge for ARM64
#   make install    # installs binary + config + systemd unit on the board
#
# The board build needs the VOXL SDK headers + libmodal-pipe, which
# only exist inside the voxl-cross image / on the board. It CANNOT
# be compile-checked in the Outride sandbox (no voxl-cross
# toolchain) — the bench step (§10.2 of the spec) runs `make` on
# the board / in voxl-cross.
#
# HOST TEST (system gcc, no SDK needed):
#   make test       # builds + runs test_harness (voxl_translate.c
#                   # against the stub headers) — MUST pass here.
#
# Variables (override on the command line if your voxl-cross
# install differs):
#   CROSS   — cross-compiler prefix (empty = native gcc; the
#             voxl-cross image provides aarch64-linux-gnu-gcc)
#   SDK_INC — SDK headers (modal_pipe_client.h, pipe_interfaces/)
#   SDK_LIB — SDK libs (libmodal_pipe)

CROSS   ?= aarch64-linux-gnu-
SDK_INC ?= /usr/include
SDK_LIB ?= /usr/lib

CC      := $(CROSS)gcc
CFLAGS  ?= -O2 -Wall -Wextra -std=c11
LDFLAGS ?=
LDLIBS  := -lmodal_pipe -lm -lpthread

BRIDGE  := voxl-outride-bridge
SRCS    := voxl-outride-bridge.c voxl_translate.c voxl_dedup.c
OBJS    := $(SRCS:.c=.o)

# Host test harness (system gcc, stub headers — no SDK).
HOST_CC := gcc
HARNESS := test_harness
HARNESS_SRCS := test_harness.c voxl_translate.c voxl_dedup.c

.PHONY: all install test clean

all: $(BRIDGE)

$(BRIDGE): $(SRCS) voxl_translate.h voxl_dedup.h
	$(CC) $(CFLAGS) -I$(SDK_INC) $(SRCS) -L$(SDK_LIB) $(LDLIBS) \
		-o $(BRIDGE)

# Install on the board (run as root on the VOXL):
#   binary -> /usr/bin, example config -> /etc/modalai (never
#   overwrites an existing config), unit -> /etc/systemd/system.
install: $(BRIDGE)
	install -D -m 0755 $(BRIDGE) /usr/bin/$(BRIDGE)
	install -D -m 0644 voxl-outride-bridge.conf.example \
		/etc/modalai/voxl-outride-bridge.conf.example
	@if [ ! -f /etc/modalai/voxl-outride-bridge.conf ]; then \
		install -m 0644 voxl-outride-bridge.conf.example \
			/etc/modalai/voxl-outride-bridge.conf; \
		echo "installed default config — EDIT IT (sensor id, HFOV, app IP)"; \
	else \
		echo "kept existing /etc/modalai/voxl-outride-bridge.conf"; \
	fi
	install -D -m 0644 voxl-outride-bridge.service \
		/etc/systemd/system/voxl-outride-bridge.service
	systemctl daemon-reload
	@echo "enable with: systemctl enable --now voxl-outride-bridge"

test: $(HARNESS)
	./$(HARNESS)

$(HARNESS): $(HARNESS_SRCS) voxl_translate.h voxl_dedup.h \
		stub_headers/pipe_interfaces/ai_detection_t.h \
		stub_headers/pipe_interfaces/vio_data_t.h
	$(HOST_CC) -std=c11 -Wall -Wextra \
		-I stub_headers -I . \
		$(HARNESS_SRCS) -lm -o $(HARNESS)

clean:
	rm -f $(BRIDGE) $(OBJS) $(HARNESS)
