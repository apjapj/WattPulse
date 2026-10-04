# WattPulse developer targets. Nothing here is needed to run the tool.

SHELL := /bin/bash
SHELLCHECK ?= shellcheck
SHELLCHECK_FLAGS ?= --severity=warning

SHELL_SOURCES := wattpulse.sh $(wildcard lib/*.sh) tests/run-tests.sh
SHELL_SINKS := $(wildcard plugins/*.sh)

.PHONY: help test lint check selftest doctor clean

help:
	@echo "make test       run the test suite (no hardware, no root)"
	@echo "make lint       run $(SHELLCHECK) over the tool, library, sinks and tests"
	@echo "make check      lint then test, what CI runs"
	@echo "make selftest   internal arithmetic and parser checks"
	@echo "make doctor     report hardware, tools and sink status on this machine"

test:
	./tests/run-tests.sh

lint:
	@command -v $(SHELLCHECK) >/dev/null 2>&1 \
		|| { echo "$(SHELLCHECK) is not installed: apt install shellcheck"; exit 1; }
	$(SHELLCHECK) $(SHELLCHECK_FLAGS) $(SHELL_SOURCES) $(SHELL_SINKS)

check: lint test

selftest:
	./wattpulse.sh --selftest

doctor:
	./wattpulse.sh --doctor

clean:
	rm -f wattpulse_*.log