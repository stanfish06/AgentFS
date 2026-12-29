OUT ?= ../zig-out/bin
RESULTS ?= ../bench/results
SAMPLES ?= 100
BYTES ?= 4096
TARGET := $(OUT)/agentfs-files
GO := go
SOURCES := $(filter-out %_test.go,$(wildcard *.go))

.PHONY: all fmt lint test check bench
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

bench: all
	$(GO) run ./cmd/bench -binary "$(TARGET)" -results "$(RESULTS)" -samples "$(SAMPLES)" -bytes "$(BYTES)"
