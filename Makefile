# ogent Makefile - delegates to makem.sh for build automation
# See: https://github.com/alphapapa/makem.sh

EMACS ?= emacs
MAKEM = ./makem.sh --emacs="$(EMACS)" $(REPORT)

# Machine reports apply to the makem-backed targets listed in help.
ifeq ($(format),json)
REPORT = --json
else ifneq ($(format),)
$(error Unsupported format '$(format)'; use format=json or omit format)
endif

# macOS compatibility: makem.sh requires GNU coreutils and getopt.
# If on macOS with Homebrew, prepend GNU tools to PATH.
UNAME := $(shell uname)
ifeq ($(UNAME),Darwin)
  # GNU coreutils (for mktemp, readlink, etc.)
  ifneq ($(wildcard /opt/homebrew/opt/coreutils/libexec/gnubin),)
    export PATH := /opt/homebrew/opt/coreutils/libexec/gnubin:$(PATH)
  else ifneq ($(wildcard /usr/local/opt/coreutils/libexec/gnubin),)
    export PATH := /usr/local/opt/coreutils/libexec/gnubin:$(PATH)
  endif
  # GNU getopt (for long options)
  ifneq ($(wildcard /opt/homebrew/opt/gnu-getopt/bin),)
    export PATH := /opt/homebrew/opt/gnu-getopt/bin:$(PATH)
  else ifneq ($(wildcard /usr/local/opt/gnu-getopt/bin),)
    export PATH := /usr/local/opt/gnu-getopt/bin:$(PATH)
  endif
endif

# Verbosity: v=1 for -v, v=2 for -vv, v=3 for -vvv
ifdef v
ifeq ($(v),1)
VERBOSE = -v
else ifeq ($(v),2)
VERBOSE = -vv
else ifeq ($(v),3)
VERBOSE = -vvv
endif
endif

# Sandbox mode: sandbox=1 for temp sandbox, sandbox=DIR for specific dir
ifdef sandbox
ifeq ($(sandbox),1)
SANDBOX = --sandbox
else
SANDBOX = --sandbox=$(sandbox)
endif
endif

# Install dependencies and linters
ifdef install-deps
INSTALL_DEPS = --install-deps
endif

ifdef install-linters
INSTALL_LINTERS = --install-linters
endif

# Debug mode
ifdef debug
DEBUG = --debug
endif

.PHONY: all lint test compile batch interactive sandbox sandbox-test sandbox-lint demo bench help clean recompile test-isolation offline-test test-build-report

# Default: run all lints and tests
all:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) $(INSTALL_LINTERS) all

# Lint all source files
lint:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) $(INSTALL_LINTERS) lint

# Run all tests
test:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) test

# Exercise machine reports against actual Emacs in an independent Git fixture.
test-build-report:
	@EMACS="$(EMACS)" bash ./test/makem-report-tests.sh

# Store-integrity hash audit (ogent-aq8.4): hash every real-store path,
# run the full ert suite, re-hash, and fail on any drift.  Belt to the
# test-helper tripwire's suspenders.
test-isolation:
	@EMACS="$(EMACS)" ./test/store-integrity.sh

# Actual runtime dependencies, loopback HTTP/SSE and fixture CLI processes.
# Set OGENT_ELPA_DIR; optionally set OGENT_GPTEL_DIR to test a pinned version.
offline-test:
	@EMACS="$(EMACS)" ./test/offline/run.sh

# Byte-compile source files (via makem.sh)
compile:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) compile

# Remove all byte-compiled files
clean:
	@find lisp/ test/ -name "*.elc" -delete
	@echo "Removed all .elc files" $(if $(REPORT),>&2)

# Clean and recompile all elisp files (use after code changes)
recompile: clean
	@$(MAKE) --no-print-directory compile

# Run Emacs in batch mode with project loaded
batch:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) batch

# Run Emacs interactively with project loaded
interactive:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) interactive

# Run tests in a clean sandbox
sandbox-test:
	@$(MAKEM) -v --sandbox --install-deps test

# Run benchmarks on freshly compiled code.  Options: see test/ogent-bench.el.
bench: compile
	@$(EMACS) -Q --batch -L lisp -L lisp/ui \
		--eval "(setq load-prefer-newer t)" \
		-l test/ogent-bench.el \
		-f ogent-run-benchmarks

# Run interactive Emacs in a clean sandbox (for development/testing)
sandbox:
	@$(MAKEM) -v --sandbox --install-deps interactive

# Run lint in a clean sandbox with all linters
sandbox-lint:
	@$(MAKEM) -v --sandbox --install-deps --install-linters lint

# Launch demo sandbox for manual validation (legacy target)
demo:
	$(EMACS) -Q sandbox/demo.org

# Catch-all rule for other makem.sh targets
%:
	@$(MAKEM) $(DEBUG) $(VERBOSE) $(SANDBOX) $(INSTALL_DEPS) $(INSTALL_LINTERS) $(@)

help:
	@echo "ogent Makefile targets:"
	@echo ""
	@echo "  make all          - Run all lints and tests"
	@echo "  make lint         - Run all linters (checkdoc, compile, package-lint)"
	@echo "  make test         - Run all tests"
	@echo "  make test-build-report - Verify machine reports against real compiler/ERT fixtures"
	@echo "  make test-isolation - Verify the suite never writes real user stores"
	@echo "  make offline-test - Replay workflows with real dependencies (OGENT_ELPA_DIR required)"
	@echo "  make compile      - Byte-compile source files"
	@echo "  make recompile    - Clean and compile; failures remain nonzero"
	@echo "  make clean        - Remove generated lisp/ and test/ bytecode"
	@echo "  make bench        - Compile and run performance benchmarks"
	@echo "  make batch        - Run Emacs in batch mode with project loaded"
	@echo "  make interactive  - Run Emacs interactively with project loaded"
	@echo "  make sandbox      - Run interactive Emacs in clean sandbox"
	@echo "  make sandbox-test - Run tests in clean sandbox environment"
	@echo "  make sandbox-lint - Run all linters in clean sandbox"
	@echo "  make demo         - Launch demo.org in minimal Emacs"
	@echo ""
	@echo "Options (pass as var=val):"
	@echo "  v=1|2|3           - Verbosity level (-v, -vv, -vvv)"
	@echo "  sandbox=1|DIR     - Run in sandbox mode"
	@echo "  install-deps=1    - Auto-install package dependencies"
	@echo "  install-linters=1 - Auto-install linting tools"
	@echo "  debug=1           - Enable debug mode"
	@echo "  EMACS=PATH        - Select the Emacs executable for every target"
	@echo "  format=json       - Versioned report for makem-backed targets; diagnostics on stderr"
	@echo "  NO_COLOR=1        - Disable color (nonterminal stderr is already plain)"
	@echo ""
	@echo "Examples:"
	@echo "  make test v=2                    - Run tests with verbose output"
	@echo "  make lint sandbox=1              - Lint in clean sandbox"
	@echo "  make all sandbox=1 install-deps=1 - Full CI-like run"
	@echo "  make test format=json            - Actual ERT run with structured results"
	@echo "  ./makem.sh --capabilities --json  - Discover tasks and exit codes without Emacs"
	@echo ""
	@echo "Additional makem.sh rules (use make <rule>):"
	@echo "  lint-checkdoc, lint-compile, lint-declare, lint-indent,"
	@echo "  lint-package, lint-regexps, test-ert, test-buttercup"
	@echo ""
	@echo "Agent discovery (after loading ogent; no provider requests):"
	@echo "  (ogent-agent-capabilities 'json) - Live tool contracts and approval policy"
	@echo "  (ogent-agent-guide)             - Paste-ready SDK handbook"
	@echo "  (ogent-agent-triage 'json)       - Discovery plus local health and next actions"
	@echo "  (ogent-doctor-batch nil 'json)   - JSON health; exit 0 ok/info, 1 warning, 2 error"
