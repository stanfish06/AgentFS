# The host and the disposable images run the same Linux binary.
OUT ?= ../zig-out/bin
CACHE ?= $(shell command -v ccache)
TARGET := $(OUT)/viewfs
SOURCES := viewfs.c mount.c session.c
HEADERS := viewfs.h
OBJECTS := $(SOURCES:%.c=$(OUT)/.viewfs/%.o)
CFLAGS ?= -O2 -g
CFLAGS += -std=c17 -Wall -Wextra -Werror -Wformat=2 -fno-strict-aliasing
CPPFLAGS += -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64
LDFLAGS ?= -static $(if $(VIEWFS_STATIC_LIBS),-L$(VIEWFS_STATIC_LIBS))

.PHONY: all fmt lint test check
all: $(TARGET)

$(TARGET): $(OBJECTS)
	$(CC) $(OBJECTS) $(LDFLAGS) -o "$@"

$(OUT)/.viewfs/%.o: %.c $(HEADERS) Makefile
	mkdir -p "$(@D)"
	$(CACHE) $(CC) $(CPPFLAGS) $(CFLAGS) -c "$<" -o "$@"

fmt:
	clang-format -i $(SOURCES) $(HEADERS)
	ruff format tests.py
	ruff check --fix tests.py

lint:
	clang-format --dry-run --Werror $(SOURCES) $(HEADERS)
	ruff format --check tests.py
	ruff check tests.py
	ty check tests.py --error-on-warning

test: $(TARGET)
	python3 tests.py "$(TARGET)" protocol

check: test
	python3 tests.py "$(TARGET)" mounted
