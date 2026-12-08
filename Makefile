# WattPulse developer and install targets.
#
# `make install` copies the tool, the reader and sink libraries, and the units.
# It never writes to a configuration file: wattpulse.conf is left for the user to
# create, because it holds credentials.

SHELL := /bin/bash
SHELLCHECK ?= shellcheck
SHELLCHECK_FLAGS ?= --severity=warning

PREFIX ?= /usr/local
DESTDIR ?=
BINDIR := $(DESTDIR)$(PREFIX)/bin
LIBDIR := $(DESTDIR)$(PREFIX)/share/wattpulse
DOCDIR := $(DESTDIR)$(PREFIX)/share/doc/wattpulse
MANDIR := $(DESTDIR)$(PREFIX)/share/man/man1
UNITDIR := $(DESTDIR)/etc/systemd/system
COMPDIR := $(DESTDIR)$(PREFIX)/share/bash-completion/completions
SYSCONFDIR := $(DESTDIR)/etc

# The library is split by concern and the directories name the concern, so the
# lint and install lists follow the tree rather than an enumeration that drifts
# out of date the first time a module is added.
LIB_DIRS := core cli events sinks ui modes
SHELL_LIB := lib/common.sh $(wildcard lib/core/*.sh) $(wildcard lib/cli/*.sh) \
             $(wildcard lib/events/*.sh) $(wildcard lib/sinks/*.sh) \
             $(wildcard lib/ui/*.sh) $(wildcard lib/modes/*.sh)
SHELL_SOURCES := wattpulse.sh $(SHELL_LIB) tests/run-tests.sh
SHELL_READERS := $(wildcard lib/readers/*.sh)
SHELL_SINKS := $(wildcard plugins/*.sh)
SHELL_TESTS := $(wildcard tests/readers/*.sh) $(wildcard tests/features/*.sh) \
               $(wildcard tests/prometheus/*.sh) $(wildcard tests/sinks/*.sh)

.PHONY: help test lint check selftest doctor install uninstall install-units \
        install-config metrics web package deb rpm

help:
	@echo "make test          run every test suite (no hardware, no root)"
	@echo "make lint          run $(SHELLCHECK) over the tool, readers, sinks and tests"
	@echo "make check         lint then test, what CI runs"
	@echo "make selftest      internal arithmetic and parser checks"
	@echo "make doctor        report hardware, readers, tools and sinks on this machine"
	@echo "make install       install to $(PREFIX), config left to you"
	@echo "make package       build the .deb and .rpm under dist/"
	@echo "make install-units install the systemd units and enable the check timer"
	@echo "make install-config  print the paths of the files install would touch"
	@echo "make metrics       write Prometheus text for node_exporter locally"
	@echo "make web           serve the cost calculator PWA on http://localhost:18650"

test:
	./tests/run-tests.sh
	./tests/readers/run-reader-tests.sh
	./tests/features/run-feature-tests.sh
	./tests/prometheus/run-prom-tests.sh
	./tests/sinks/run-sink-tests.sh
	./tests/cost/run-cost-tests.sh

lint:
	@command -v $(SHELLCHECK) >/dev/null 2>&1 \
		|| { echo "$(SHELLCHECK) is not installed: apt install shellcheck"; exit 1; }
	$(SHELLCHECK) $(SHELLCHECK_FLAGS) $(SHELL_SOURCES) $(SHELL_READERS) $(SHELL_SINKS) \
		$(SHELL_TESTS) packaging/completions/wattpulse.bash

check: lint test

selftest:
	./wattpulse.sh --selftest

doctor:
	./wattpulse.sh --doctor

# A local textfile for node_exporter, for trying the dashboard without installing.
metrics:
	@mkdir -p /tmp/wattpulse-textfile
	@echo "writing /tmp/wattpulse-textfile/wattpulse.prom; point node_exporter at it"
	@./wattpulse.sh --quiet -t 0 -i 5 --metrics /tmp/wattpulse-textfile/wattpulse.prom \
		--no-history --no-journal & \
	 sleep 12; kill $$ 2>/dev/null; head -4 /tmp/wattpulse-textfile/wattpulse.prom

# The PWA cost calculator. 18650 is the cell size of a lithium battery, and it
# is not a port anything else on a normal machine claims.
web:
	@echo "cost calculator on http://localhost:18650/ (Ctrl-C stops it)"
	python3 -m http.server 18650 -d web

install:
	install -d $(BINDIR) $(LIBDIR) $(DOCDIR) $(MANDIR) $(SYSCONFDIR) $(UNITDIR)
	install -m 0755 wattpulse.sh $(BINDIR)/wattpulse
	install -d $(LIBDIR)/lib/readers $(LIBDIR)/plugins
	@for d in $(LIB_DIRS); do install -d $(LIBDIR)/lib/$$d; done
	install -m 0644 lib/*.sh $(LIBDIR)/lib/
	@for d in $(LIB_DIRS); do install -m 0644 lib/$$d/*.sh $(LIBDIR)/lib/$$d/; done
	install -m 0644 lib/readers/*.sh $(LIBDIR)/lib/readers/
	install -m 0644 plugins/*.sh $(LIBDIR)/plugins/
	install -m 0755 plugins/*.sh $(LIBDIR)/plugins/
	install -m 0644 README.md CHANGELOG.md wattpulse.conf.example $(DOCDIR)/
	install -m 0644 docs/*.md $(DOCDIR)/
	install -m 0644 packaging/grafana/*.json $(DOCDIR)/
	install -m 0644 packaging/wattpulse.1 $(MANDIR)/wattpulse.1
	install -d $(COMPDIR)
	install -m 0644 packaging/completions/wattpulse.bash $(COMPDIR)/wattpulse
	install -d $(DOCDIR)/node_exporter
	install -m 0644 packaging/node_exporter/*.yml $(DOCDIR)/node_exporter/
	install -m 0644 packaging/node_exporter/*.service $(UNITDIR)/
	@if [ -z "$(DESTDIR)" ]; then \
		echo "installed. The tool is at $(BINDIR)/wattpulse"; \
		echo "The units were not installed. For those: make install-units"; \
		echo "Configuration: copy $(DOCDIR)/wattpulse.conf.example to $(SYSCONFDIR)/wattpulse.conf and chmod 600"; \
	fi

install-units:
	install -d $(UNITDIR)
	install -m 0644 packaging/systemd/*.service packaging/systemd/*.timer $(UNITDIR)/
	@if [ -z "$(DESTDIR)" ]; then \
		systemctl daemon-reload; \
		echo "units installed. Enable the under-load check with:"; \
		echo "  systemctl enable --now wattpulse-check.timer"; \
		echo "Enable continuous monitoring with:"; \
		echo "  systemctl enable --now wattpulse.service"; \
	fi

install-config:
	@echo "install would create:"
	@echo "  $(BINDIR)/wattpulse"
	@echo "  $(LIBDIR)/lib/*.sh and $(LIBDIR)/lib/{core,cli,events,sinks,ui,modes,readers}/*.sh"
	@echo "  $(LIBDIR)/plugins/*.sh"
	@echo "  $(DOCDIR)/README.md, CHANGELOG.md, *.md, grafana/*.json"
	@echo "  $(MANDIR)/wattpulse.1"
	@echo "  $(COMPDIR)/wattpulse"
	@echo "  $(UNITDIR)/wattpulse*.service, wattpulse-check.timer, node_exporter-wattpulse.service"
	@echo "  $(DOCDIR)/node_exporter/*.yml  (prometheus scrape config and alert rules)"
	@echo
	@echo "it would not touch:"
	@echo "  $(SYSCONFDIR)/wattpulse.conf  (create it yourself; it holds credentials)"

uninstall:
	rm -f $(BINDIR)/wattpulse $(MANDIR)/wattpulse.1 $(COMPDIR)/wattpulse
	rm -rf $(LIBDIR)
	rm -f $(UNITDIR)/wattpulse.service $(UNITDIR)/wattpulse-check.service \
		$(UNITDIR)/wattpulse-check.timer $(UNITDIR)/wattpulse-metrics.service
	@if [ -z "$(DESTDIR)" ]; then systemctl daemon-reload 2>/dev/null || true; fi
	@echo "left in place on purpose:"
	@echo "  $(SYSCONFDIR)/wattpulse.conf and ~/.local/state/wattpulse/history.csv"

# Package dirs are build artefacts, never installed by make install.
package: deb rpm

deb:
	OUT=$(CURDIR)/dist ./packaging/deb/build.sh

rpm:
	OUT=$(CURDIR)/dist ./packaging/rpm/build.sh

clean:
	rm -f wattpulse_*.log
	rm -rf dist