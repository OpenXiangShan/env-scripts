VERILATOR ?= verilator
RTL_DIR   := ../rtl
COMMON_DIR := ../../common
SRC_RTL_COMMON := ../../../src/rtl/common
OBJ_DIR   := obj_dir
SER_OBJ_DIR := obj_dir_ser
TARGET    := $(OBJ_DIR)/Vtb_vuart_top
SER_TARGET := $(SER_OBJ_DIR)/Vtb_gbus_serializer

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

.PHONY: all run test lint clean

all: $(TARGET) $(SER_TARGET)

$(TARGET): $(RTL_SRCS) tb_vuart.cpp
	$(VERILATOR) $(VERILATOR_FLAGS) $(RTL_SRCS) tb_vuart.cpp

$(SER_TARGET): $(SER_SRCS) tb_gbus_serializer.cpp $(SRC_RTL_COMMON)/axi_macros.svh
	$(VERILATOR) $(SER_FLAGS) $(SER_SRCS) tb_gbus_serializer.cpp

test: run

run: $(TARGET) $(SER_TARGET)
	$(TARGET)
	$(SER_TARGET)

lint:
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR)/vuart $(RTL_DIR)/vuart/uvhs_vuart_afifo.sv
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR) $(RTL_DIR)/uvhs_peri_demux.sv
	$(VERILATOR) --lint-only -Wall -I$(RTL_DIR)/vuart $(RTL_DIR)/vuart/uvhs_vuart_16550.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -I$(RTL_DIR) $(RTL_DIR)/uvhs_io_csr_hub.sv sim_generalBD.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY -I$(RTL_DIR) -I$(RTL_DIR)/vuart \
		$(RTL_DIR)/uvhs_io_subsys.sv $(RTL_DIR)/uvhs_peri_demux.sv $(RTL_DIR)/uvhs_io_csr_hub.sv \
		$(RTL_DIR)/vuart/uvhs_vuart_16550.sv $(RTL_DIR)/vuart/uvhs_vuart_afifo.sv sim_generalBD.sv

	# The testbench drives the bus stub hierarchically only when it is the top.
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN $(SER_SRCS)
	$(VERILATOR) --lint-only --top-module uvhs_gbus_host_wrapper $(GBUS_FLAGS) -Wno-UNDRIVEN -DUVHS_VUART_ENABLE $(SER_SRCS)

clean:
	rm -rf $(OBJ_DIR) $(SER_OBJ_DIR)
