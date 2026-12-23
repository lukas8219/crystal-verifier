SHELL := /bin/bash
LLVM_BIN := /usr/lib/llvm-18/bin
export PATH := $(HOME)/.elan/bin:$(LLVM_BIN):$(PATH)

CRYSTAL ?= crystal
LAVINMQ_DIR ?= /home/antigravity/lukas8219/lavinmq
LAVINMQ_CRYSTAL_PATH := $(LAVINMQ_DIR)/lib:$(shell $(CRYSTAL) env CRYSTAL_PATH)

BIN := bin/crystal-verifier
SOURCES := $(shell find src -name '*.cr' 2>/dev/null)

.PHONY: all test format lean audit-axioms audit-negative conformance sweep-lavinmq clean

all: $(BIN)

bin:
	mkdir -p bin

$(BIN): $(SOURCES) | bin
	$(CRYSTAL) build src/crystal_verifier.cr -o $@

test:
	$(CRYSTAL) spec

format:
	$(CRYSTAL) tool format --check

lean:
	cd lean && lake build

audit-axioms:
	./scripts/audit_axioms.sh

audit-negative:
	./scripts/test_audit_negative.sh

conformance: $(BIN) lean
	./$(BIN) conformance --all

sweep-lavinmq: $(BIN)
	CRYSTAL_PATH="$(LAVINMQ_CRYSTAL_PATH)" ./$(BIN) sweep $(LAVINMQ_DIR)/src/lavinmq.cr --manifest targets/lavinmq_m2_mt.toml --output reports/lavinmq_m2_mt_report.json

clean:
	rm -rf bin/ tmp/
