# SOME/IP-over-eth generation example. All generation + build rules are shared in
# examples/common.mk so every example runs the identical pipeline.
REPO ?= ../..
# `make run` passes the address the node's endpoint binds, not a CAN interface
RUN_IFACE = 127.0.0.1
include $(REPO)/examples/common.mk

# This image against vsomeip, both ways (interop/interop.py, docs/someip.md "Interop"). By hand,
# not in CI: vsomeip is several minutes of C++ to build.
VSOMEIP := $(REPO)/third_party/vsomeip/install
.PHONY: interop
interop: all bin/interop_peer
	python3 interop/interop.py

bin/interop_peer: interop/peer.cpp $(VSOMEIP)/include/vsomeip/vsomeip.hpp
	@mkdir -p bin
	$(CXX) -std=c++20 -O1 -Wall -Wextra -o $@ $< -I$(VSOMEIP)/include -L$(VSOMEIP)/lib -lvsomeip3 -lpthread \
	  -Wl,-rpath,$(abspath $(VSOMEIP)/lib)

$(VSOMEIP)/include/vsomeip/vsomeip.hpp:
	@echo "vsomeip is not built: run 'make deps-vsomeip' in the repo root" >&2; exit 1
