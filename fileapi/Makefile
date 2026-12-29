OUT ?= ../zig-out/bin
RESULTS ?= ../bench/results
SAMPLES ?= 100
BYTES ?= 4096
TARGET := $(OUT)/agentfs-files
BENCH := $(OUT)/agentfs-files-bench
GO := go
SOURCES := $(filter-out %_test.go,$(wildcard *.go))

.PHONY: all fmt lint test check bench bench-build
all: $(TARGET)

$(TARGET): $(SOURCES) go.mod Makefile
	mkdir -p "$(@D)"
	CGO_ENABLED=0 $(GO) build -trimpath -o "$@" .

fmt:
	gofmt -w *.go cmd/bench/*.go

lint:
	@test -z "$$(gofmt -l *.go cmd/bench/*.go)" || { gofmt -l *.go cmd/bench/*.go; exit 1; }
	$(GO) vet ./...

test:
	$(GO) test ./...

check: all lint test
	$(GO) test -race ./...

$(BENCH): $(wildcard cmd/bench/*.go) go.mod Makefile
	mkdir -p "$(@D)"
	CGO_ENABLED=0 $(GO) build -trimpath -o "$@" ./cmd/bench

bench-build: all $(BENCH)

bench: bench-build
	"$(BENCH)" -binary "$(TARGET)" -results "$(RESULTS)" -samples "$(SAMPLES)" -bytes "$(BYTES)"
