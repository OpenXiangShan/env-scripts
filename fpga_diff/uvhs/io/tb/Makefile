VERILATOR ?= verilator
RTL_DIR   := ../rtl
RTL_VIRTIO := $(RTL_DIR)/virtio
COMMON_DIR := ../../common
SRC_RTL_COMMON := ../../../src/rtl/common
OBJ_DIR   := obj_dir
SER_OBJ_DIR := obj_dir_ser
VIRTIO_OBJ_DIR := obj_dir_virtio
TARGET    := $(OBJ_DIR)/Vtb_vuart_top
SER_TARGET := $(SER_OBJ_DIR)/Vtb_gbus_serializer
VIRTIO_TARGET := $(VIRTIO_OBJ_DIR)/Vtb_virtio_top

RTL_SRCS := \
	$(RTL_DIR)/vuart/uvhs_vuart_afifo.sv \
	$(RTL_DIR)/vuart/uvhs_vuart_16550.sv \
	$(RTL_DIR)/uvhs_peri_demux.sv \
	$(RTL_DIR)/uvhs_io_csr_hub.sv \
	$(RTL_DIR)/uvhs_io_subsys.sv \
	sim_generalBD.sv \
	tb_vuart_top.sv

SER_SRCS := \
	sim_gbus_axilite_cdc.sv \
	$(COMMON_DIR)/uvhs_gbus_axi_to_axis.sv \
	$(COMMON_DIR)/uvhs_gbus_z16.sv \
	$(COMMON_DIR)/uvhs_gbus_c2h_dma.sv \
	$(COMMON_DIR)/uvhs_generalbd_axilite_bridge.sv \
	$(COMMON_DIR)/uvhs_gbus_host_wrapper.sv \
	$(RTL_DIR)/vuart/uvhs_vuart_afifo.sv \
	$(RTL_DIR)/vuart/uvhs_vuart_16550.sv \
	$(RTL_DIR)/uvhs_io_csr_hub.sv \
	sim_generalBD.sv \
	tb_gbus_serializer.sv

VIRTIO_SRCS := \
	$(RTL_VIRTIO)/uvhs_async_fifo.sv \
	$(RTL_VIRTIO)/uvhs_virtio_mmio_gbus.sv \
	$(RTL_VIRTIO)/uvhs_gbus_dma_bridge.sv \
	$(RTL_DIR)/uvhs_peri_demux.sv \
	$(RTL_DIR)/uvhs_io_csr_hub.sv \
	sim_generalBD.sv

SUBSYS_SRCS := $(VIRTIO_SRCS) $(RTL_DIR)/uvhs_io_subsys.sv \
	$(RTL_DIR)/vuart/uvhs_vuart_16550.sv $(RTL_DIR)/vuart/uvhs_vuart_afifo.sv sim_generalBus.sv

VERILATOR_FLAGS := \
	--cc --exe --build -j 0 \
	--top-module tb_vuart_top \
	-Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL \
	-I$(RTL_DIR) -I$(RTL_DIR)/vuart \
	--Mdir $(OBJ_DIR)

GBUS_FLAGS := \
	-Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
	-DNO_DIFF -DCONFIG_DIFFTEST_HOST_AXIS_WIDTH=256 -DCONFIG_DIFFTEST_HOST_AXIS_BYTES=32 \
	-I$(RTL_DIR) -I$(RTL_DIR)/vuart -I$(COMMON_DIR) -I$(SRC_RTL_COMMON)

SER_FLAGS := --cc --exe --build -j 0 --top-module tb_gbus_serializer \
	$(GBUS_FLAGS) -DUVHS_VUART_ENABLE -DUVHS_VIRTIO_ENABLE --Mdir $(SER_OBJ_DIR)

VIRTIO_FLAGS := --cc --exe --build -j 0 --top-module tb_virtio_top \
	-Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
	-I$(RTL_DIR) -I$(RTL_VIRTIO) --Mdir $(VIRTIO_OBJ_DIR)

.PHONY: all run test e2e lint clean

all: $(TARGET) $(SER_TARGET) $(VIRTIO_TARGET)

$(TARGET): $(RTL_SRCS) tb_vuart.cpp
	$(VERILATOR) $(VERILATOR_FLAGS) $(RTL_SRCS) tb_vuart.cpp

$(SER_TARGET): $(SER_SRCS) tb_gbus_serializer.cpp $(SRC_RTL_COMMON)/axi_macros.svh
	$(VERILATOR) $(SER_FLAGS) $(SER_SRCS) tb_gbus_serializer.cpp

$(VIRTIO_TARGET): $(VIRTIO_SRCS) tb_virtio_top.sv tb_virtio.cpp ../host/common/gbus_rpc_proto.h
	$(VERILATOR) $(VIRTIO_FLAGS) $(VIRTIO_SRCS) tb_virtio_top.sv tb_virtio.cpp

test: run e2e

run: all
	$(TARGET)
	$(SER_TARGET)
	$(VIRTIO_TARGET)

# The IRQ fault case requires the daemon to fail; R7 preserves a prior DMA epoch.
e2e: $(VIRTIO_TARGET)
	$(MAKE) -C ../host build/uvhs_virtiod
	@set -e; dir=$$(mktemp -d $(VIRTIO_OBJ_DIR)/e2e.XXXXXX); \
	trap 'rm -rf "$$dir"' EXIT; \
	for mode in e2e e2e-irq-fail e2e-r7; do \
		flags=; expected=0; rc=0; \
		case $$mode in e2e-irq-fail) expected=1;; e2e-r7) flags=--no-reset;; esac; \
		truncate -s 16M "$$dir/$$mode.img"; \
		timeout 60 $(VIRTIO_TARGET) --$$mode-sock "$$dir/sock" & server=$$!; \
		until [ -S "$$dir/sock" ]; do kill -0 $$server; sleep 0.01; done; \
		../host/build/uvhs_virtiod --transport mock --sock "$$dir/sock" \
			--image "$$dir/$$mode.img" --swrite-poll-limit 64 $$flags || rc=$$?; \
		wait $$server; \
		test $$rc -eq $$expected; \
	done

lint:
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR)/vuart $(RTL_DIR)/vuart/uvhs_vuart_afifo.sv
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR) $(RTL_DIR)/uvhs_peri_demux.sv
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR)/vuart $(RTL_DIR)/vuart/uvhs_vuart_16550.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -I$(RTL_DIR) $(RTL_DIR)/uvhs_io_csr_hub.sv sim_generalBD.sv
	$(VERILATOR) --lint-only -Wall $(RTL_VIRTIO)/uvhs_virtio_mmio_gbus.sv
	$(VERILATOR) --lint-only -Wall --top-module uvhs_gbus_dma_bridge -GADDR_WIDTH=36 \
		$(RTL_VIRTIO)/uvhs_gbus_dma_bridge.sv $(RTL_VIRTIO)/uvhs_async_fifo.sv
	$(VERILATOR) --lint-only -Wall --top-module uvhs_gbus_dma_bridge -GADDR_WIDTH=36 -GDATA_WIDTH=256 \
		$(RTL_VIRTIO)/uvhs_gbus_dma_bridge.sv $(RTL_VIRTIO)/uvhs_async_fifo.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module uvhs_io_subsys -DUVHS_VUART_ENABLE $(SUBSYS_SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module uvhs_io_subsys -DUVHS_VIRTIO_ENABLE \
		-GENABLE_VUART=0 -GENABLE_VIRTIO=1 -GDMA_ADDR_WIDTH=36 $(SUBSYS_SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module uvhs_io_subsys -DUVHS_VIRTIO_ENABLE \
		-DUVHS_VUART_ENABLE -GENABLE_VIRTIO=1 -GDMA_ADDR_WIDTH=36 $(SUBSYS_SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME --top-module uvhs_io_subsys -DUVHS_VIRTIO_ENABLE \
		-DUVHS_VUART_ENABLE -GENABLE_VIRTIO=1 -GDMA_ADDR_WIDTH=36 -GDMA_DATA_WIDTH=256 \
		-DSIM_GBUS_256 -GUSE_EXT_GBD=1 -GSYNC_CPU_RSTN_GBUS=0 $(SUBSYS_SRCS)

	# The testbench drives the bus stub hierarchically only when it is the top.
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN $(SER_SRCS)
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN -DUVHS_VUART_ENABLE $(SER_SRCS)
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN -DUVHS_VIRTIO_ENABLE $(SER_SRCS)
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN \
		-DUVHS_VUART_ENABLE -DUVHS_VIRTIO_ENABLE $(SER_SRCS)

clean:
	rm -rf $(OBJ_DIR) $(SER_OBJ_DIR) $(VIRTIO_OBJ_DIR)
