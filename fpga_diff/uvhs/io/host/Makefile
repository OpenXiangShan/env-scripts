CXX ?= g++
CXXFLAGS ?= -std=c++17 -O2 -Wall -Wextra -pthread -march=x86-64 -mtune=generic
LDFLAGS ?= -pthread

UV_ROOT ?=
GBUS_RUNTIME_ROOT ?= $(if $(UV_ROOT),$(UV_ROOT)/runtime_sw_service/export/gbus_runtime,)
GBUS_INC_DIR ?= $(if $(GBUS_RUNTIME_ROOT),$(GBUS_RUNTIME_ROOT)/include,)
GBUS_LIB_DIR ?= $(if $(GBUS_RUNTIME_ROOT),$(GBUS_RUNTIME_ROOT)/lib,)
# Derive runtime libstdc++ dir from active $(CXX); fall back to UV_ROOT's
# bundled gcc10.3/lib64 only when $(CXX)'s libstdc++ lacks GLIBCXX_3.4.26
# (required by vendor libuvgbus.so on CentOS 7 hosts).
UVHS_SHLIB_DIR ?= $(shell p=$$(readlink -f "$$($(CXX) -print-file-name=libstdc++.so.6 2>/dev/null)" 2>/dev/null); \
	if [ -n "$$p" ] && [ -f "$$p" ] && strings "$$p" 2>/dev/null | grep -qm1 GLIBCXX_3.4.26; then \
		dirname "$$p"; \
	elif [ -n "$(UV_ROOT)" ] && [ -d "$(UV_ROOT)/lib/gcc10.3/lib64" ]; then \
		echo "$(UV_ROOT)/lib/gcc10.3/lib64"; \
	fi)
UVHS_RPATH = $(GBUS_LIB_DIR)$(if $(and $(strip $(UVHS_SHLIB_DIR)),$(filter-out $(GBUS_LIB_DIR),$(UVHS_SHLIB_DIR))),:$(UVHS_SHLIB_DIR),)

BUILD_DIR ?= build

COMMON_SRCS := common/gbus_client.cpp
COMMON_HDRS := common/gbus_client.h common/gbus_rpc_proto.h
VIRTIO_SRCS := virtiod/uvhs_virtiod.cpp virtiod/virtio_gbus_client.cpp $(COMMON_SRCS)
VIRTIO_HDRS := virtiod/virtio_common.h virtiod/virtio_blk.h virtiod/virtio_gbus_client.h $(COMMON_HDRS)

NATIVE_BINS := $(BUILD_DIR)/uvhs_gbusd $(BUILD_DIR)/uvhs_vuartd $(BUILD_DIR)/uvhs_virtiod
UVHS_BINS   := $(BUILD_DIR)/uvhs_gbusd_uvhs $(BUILD_DIR)/uvhs_vuartd_uvhs $(BUILD_DIR)/uvhs_virtiod_uvhs

.PHONY: all native uvhs clean test

all: native

native: $(NATIVE_BINS)

uvhs: $(UVHS_BINS)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

# Native host binaries (broker + mock transports; zero libuvgbus.so dependency)
$(BUILD_DIR)/uvhs_gbusd: gbusd/uvhs_gbusd.cpp $(COMMON_SRCS) $(COMMON_HDRS) | $(BUILD_DIR)
	$(CXX) $(CXXFLAGS) -Icommon gbusd/uvhs_gbusd.cpp $(COMMON_SRCS) -o $@ $(LDFLAGS)

$(BUILD_DIR)/uvhs_vuartd: vuartd/uvhs_vuartd.cpp $(COMMON_SRCS) $(COMMON_HDRS) | $(BUILD_DIR)
	$(CXX) $(CXXFLAGS) -Icommon vuartd/uvhs_vuartd.cpp $(COMMON_SRCS) -o $@ $(LDFLAGS) -lutil

$(BUILD_DIR)/uvhs_virtiod: $(VIRTIO_SRCS) $(VIRTIO_HDRS) | $(BUILD_DIR)
	$(CXX) $(CXXFLAGS) -Icommon -Ivirtiod $(VIRTIO_SRCS) -o $@ $(LDFLAGS)

# UVHS runtime binaries (linked against vendor libuvgbus.so; supports direct + broker + mock)
$(BUILD_DIR)/uvhs_gbusd_uvhs: gbusd/uvhs_gbusd.cpp $(COMMON_SRCS) $(COMMON_HDRS) | $(BUILD_DIR)
	@test -n "$(GBUS_RUNTIME_ROOT)" || { echo "ERROR: set UV_ROOT or GBUS_RUNTIME_ROOT to build uvhs binaries" >&2; exit 2; }
	test -f "$(GBUS_INC_DIR)/uvaps_gbus_runtime.h"
	test -f "$(GBUS_LIB_DIR)/libuvgbus.so"
	$(CXX) $(CXXFLAGS) -DUVHS_HAVE_LIBUVGBUS=1 -Icommon -I"$(GBUS_INC_DIR)" \
		gbusd/uvhs_gbusd.cpp $(COMMON_SRCS) -o $@ \
		-L"$(GBUS_LIB_DIR)" -Wl,-rpath,"$(UVHS_RPATH)" -luvgbus $(LDFLAGS)

$(BUILD_DIR)/uvhs_vuartd_uvhs: vuartd/uvhs_vuartd.cpp $(COMMON_SRCS) $(COMMON_HDRS) | $(BUILD_DIR)
	@test -n "$(GBUS_RUNTIME_ROOT)" || { echo "ERROR: set UV_ROOT or GBUS_RUNTIME_ROOT to build uvhs binaries" >&2; exit 2; }
	test -f "$(GBUS_INC_DIR)/uvaps_gbus_runtime.h"
	test -f "$(GBUS_LIB_DIR)/libuvgbus.so"
	$(CXX) $(CXXFLAGS) -DUVHS_HAVE_LIBUVGBUS=1 -Icommon -I"$(GBUS_INC_DIR)" \
		vuartd/uvhs_vuartd.cpp $(COMMON_SRCS) -o $@ \
		-L"$(GBUS_LIB_DIR)" -Wl,-rpath,"$(UVHS_RPATH)" -luvgbus $(LDFLAGS) -lutil

$(BUILD_DIR)/uvhs_virtiod_uvhs: $(VIRTIO_SRCS) $(VIRTIO_HDRS) | $(BUILD_DIR)
	@test -n "$(GBUS_RUNTIME_ROOT)" || { echo "ERROR: set UV_ROOT or GBUS_RUNTIME_ROOT to build uvhs binaries" >&2; exit 2; }
	test -f "$(GBUS_INC_DIR)/uvaps_gbus_runtime.h"
	test -f "$(GBUS_LIB_DIR)/libuvgbus.so"
	$(CXX) $(CXXFLAGS) -DUVHS_HAVE_LIBUVGBUS=1 -Icommon -Ivirtiod -I"$(GBUS_INC_DIR)" \
		$(VIRTIO_SRCS) -o $@ \
		-L"$(GBUS_LIB_DIR)" -Wl,-rpath,"$(UVHS_RPATH)" -luvgbus $(LDFLAGS)

test: native
	python3 tests/test_vuart_mux.py --bin-dir "$(CURDIR)/$(BUILD_DIR)"

clean:
	rm -rf $(BUILD_DIR)
