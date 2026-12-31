SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= vlint
DRIFT ?= drift
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git --no-pager log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
VMOD_ROOT := $(CURDIR)/.build/vmodules
VMODULES_PATH := $(VMOD_ROOT):$(shell dirname '$(CURDIR)'):$(HOME)/.vmodules
TESTS := $(wildcard *_test.v)
ORACLE_FLAGS ?=

COVERAGE_FILES := compiler.v cursor.v hir.v pikevm.v regexp.v syntax.v utf8.v utf8range.v

.PHONY: vmod-shim test coverage fmt vet lsan tsan ext-probe lint check-imports check-docs \
	oracle windows-check drift-check drift-bridge drift-gate bridge-provenance check check-ci package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/regexp'

test: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/oracle/test_regexp_oracle.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	V_C_ERROR_BUG_REPORT_DISABLED=1 VMODULES='$(VMODULES_PATH)' '$(V)' -coverage .build/cover test $(TESTS)
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 70 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(wildcard *.v) examples tools/oracle/v_runner tools/drift/tests

vet: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py --vet

lsan: vmod-shim
	@mkdir -p .build/lsan
	@for f in $(TESTS) examples/basic; do \
		slug="$${f//\//_}"; out=".build/lsan/$${slug%.v}"; \
		case "$$f" in *_test.v) extra=(-skip-running);; *) extra=();; esac; \
		echo "[asan/lsan/ubsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -g "$${extra[@]}" -gc none -cc gcc \
			-cflags '-O0 -fno-omit-frame-pointer -fsanitize=address,leak,undefined' \
			-o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
			UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TESTS); do \
		out=".build/tsan/$${f%.v}"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -skip-running -gc none -cc gcc \
			-cflags '-O1 -g -fno-omit-frame-pointer -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1:second_deadlock_stack=1 setarch "$$(uname -m)" -R "$$out"; \
	done

ext-probe: vmod-shim
	@mkdir -p .build/ext
	@cp examples/basic/main.v .build/ext/main.v
	@cd .build/ext; for flags in '' '-gc none'; do \
		VMODULES='$(VMODULES_PATH)' '$(V)' -W $$flags run main.v; \
	done

oracle: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/oracle/test_regexp_oracle.py --live $(ORACLE_FLAGS)

lint:
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

check-imports:
	python3 tools/check_imports.py

check-docs: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/check_docs.py --check-snippets

windows-check: vmod-shim
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -os windows -check examples/basic
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -gc none -os windows -check examples/basic

drift-check:
	'$(DRIFT)' check .drift

drift-bridge: drift-check vmod-shim bridge-provenance
	@mkdir -p .build/resolved
	@mktemp -d '$(CURDIR)/.build/drift-events.XXXXXXXX' > .build/last-drift-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	VJOBS=1 VMODULES='$(VMODULES_PATH):$(CURDIR)/tools/drift/bridges' DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED='$(CURDIR)/.build/resolved' DRIFT_EVENTS="$$(cat .build/last-drift-events)" \
		'$(V)' -W -gc none test tools/drift/tests
	python3 tools/drift/check_events.py "$$(cat .build/last-drift-events)"

drift-gate: drift-bridge bridge-provenance
	'$(DRIFT)' gate .drift/contracts --events "$$(cat .build/last-drift-events)" --explain

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

check: check-imports check-docs fmt vet test ext-probe lsan lint windows-check drift-gate

check-ci: check tsan oracle

package:
	tools/package.sh regexp '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
