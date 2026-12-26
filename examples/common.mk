# Shared rules for a freestanding host example: generate code from this example's config
# (ecu.toml + optional bus.dbc) with the repo tools, then build. One place so the generation
# pipeline can't drift between examples. Include after setting REPO:
#
#     REPO ?= ../..
#     include $(REPO)/examples/common.mk
#
# The example dir supplies ecu.toml (+ optional bus.dbc, app/). An example with extra targets
# (e.g. a vcan bring-up, a cross-compile) adds them after the include.
V          ?= v
NAME       := $(notdir $(CURDIR))
BLOBLY_NET ?=

.PHONY: all gen build run test clean
all: gen build

# Generate — the SAME steps for every example, so a change to [bus].fd, a new signal, or the
# trace config is reflected in the tree. Each tool is built once into this example's bin/
# (tools/tools.mk), never `v run`: two examples generating at once would share its binary (#313).
include $(REPO)/tools/tools.mk
gen: $(if $(wildcard bus.dbc),$(TOOL_dbc2cfg)) $(TOOL_ecucheck) $(TOOL_cfg2v) $(TOOL_loom2v) $(TOOL_sigmap)
	@mkdir -p gen ports sig bin
	@if [ -f bus.dbc ]; then $(TOOL_dbc2cfg) bus.dbc gen/dbc_gen.v; fi
	$(TOOL_ecucheck) ecu.toml
	$(TOOL_cfg2v) ecu.toml gen/ecu_gen.v
	$(TOOL_loom2v) ecu.toml bus.dbc sig/signals_gen.v ports/ports_gen.v gen/loom_gen.v gen/trace-manifest.csv
	$(TOOL_sigmap) ecu.toml signal-map.md

# Build: local modules (sig/app/ports/gen) + the repo framework, via V's -path. -cstrict: V's C
# compile otherwise runs with -w, which hides an implicit function declaration (a C function a
# header forgot) on gcc 13 — the error gcc 14 makes of it.
build:
	@mkdir -p bin
	cd $(REPO) && $(V) -cc $(HOST_CC) -cstrict -gc none -path "@vlib|@vmodules|.|examples/$(NAME)" -o examples/$(NAME)/bin/app examples/$(NAME)

# depend on `all` (gen + build), not just build, so a config edit is regenerated before running.
# RUN_IFACE is the interface arg(s); an example with several buses overrides it with its own list
# instead of overriding the whole recipe.
RUN_IFACE ?= vcan0
run: all
	./bin/app $(RUN_IFACE)

# Integration test: run on vcan0 and drive/assert with blobly_net (needs vcan0 up): the Lua suites by its headless
# runner (`make deps-blobly-net` in the root, or BLOBLY_NET=<checkout>), the Python ones by its Python package
# (`make deps-blobly-py`).
test: build
	BLOBLY_NET=$(BLOBLY_NET) bash $(REPO)/scripts/integration-test.sh .

# gen/ports/sig are generated but committed (browsable without building), so clean only removes
# build outputs — never tracked sources.
clean:
	rm -rf bin
