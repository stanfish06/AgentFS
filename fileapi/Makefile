OUT ?= ../zig-out/bin
TARGET := $(OUT)/agentfs-files
GO := go
SOURCES := $(filter-out %_test.go,$(wildcard *.go))

.PHONY: all fmt lint test check
all: $(TARGET)

$(TARGET): $(SOURCES) go.mod Makefile
	mkdir -p "$(@D)"
	CGO_ENABLED=0 $(GO) build -trimpath -o "$@" .

fmt:
	gofmt -w *.go

lint:
	@test -z "$$(gofmt -l *.go)" || { gofmt -l *.go; exit 1; }
	$(GO) vet ./...

test:
	$(GO) test ./...

check: all lint test
	$(GO) test -race ./...
