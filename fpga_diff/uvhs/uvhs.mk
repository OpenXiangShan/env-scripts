UVHS_ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
UVHS_COMPILATION_DIR := $(UVHS_ROOT_DIR)/uvhs/compilation
UVHS_RUNTIME_DIR := $(UVHS_ROOT_DIR)/uvhs/runtime

UVHS_PLATFORM ?= VU19P
ifeq ($(filter VU19P VP1902,$(UVHS_PLATFORM)),)
$(error UVHS_PLATFORM must be VU19P or VP1902, got '$(UVHS_PLATFORM)')
endif

ifeq ($(UVHS_PLATFORM),VP1902)
UVHS_PLATFORM_SLUG := vp1902
UVHS_KEEP_FPGAS ?= b0.f3
UVHS_SHELL_BIN := uvhs2_shell
UVHS_RT_SHELL_ARGS := -t runtime -device V1 -work
UVHS_RUNTIME_TO ?= $(strip $(UVHS_KEEP_FPGAS))
UVHS_BIND_UART_DEFAULT := 0
else
UVHS_PLATFORM_SLUG := vu19p
UVHS_KEEP_FPGAS ?= b0.f0 b0.f1 b0.f2
UVHS_SHELL_BIN := uv_shell
UVHS_RT_SHELL_ARGS := -rt_shell -workdir
UVHS_RUNTIME_TO ?=
UVHS_BIND_UART_DEFAULT := 1
endif
UVHS_PLATFORM_DIR := $(UVHS_ROOT_DIR)/uvhs/platforms/$(UVHS_PLATFORM_SLUG)
UVHS_VP1902_GLOBAL_CLOCKS ?= 14 15 16 17

ifeq ($(filter file undefined,$(origin BIND_UART)),)
UVHS_EFFECTIVE_BIND_UART := $(BIND_UART)
else
UVHS_EFFECTIVE_BIND_UART := $(UVHS_BIND_UART_DEFAULT)
endif

UVHS_TEMPLATE_DIR ?=
UVHS_UVW_AXI4_TO_DDR4_SRC ?=
DDR_ECC ?= 1
# KMH is the XiangShan target; keep the larger CPU profile enabled by default.
# NO_DIFF ties io_host_ila_trigger low, so disable the default probe script.
UVHS_PROBE_TCL ?= $(if $(filter 1,$(NO_DIFF)),,$(if $(filter kmh xiangshan,$(CPU)),$(UVHS_COMPILATION_DIR)/probe_kmh.tcl,$(UVHS_COMPILATION_DIR)/probe_ila.tcl))
UVHS_PROBE_PATH := $(if $(strip $(UVHS_PROBE_TCL)),$(abspath $(UVHS_PROBE_TCL)),)
UVHS_DDR_AXI_WIDTH ?= $(shell tclsh "$(UVHS_ROOT_DIR)/tools/cpu_axi_defines.tcl" --width "$(CPU)" "$(CORE_DIR)")
UVHS_WORK_DIR := $(ENV_SCRIPTS_HOME)/$(PRJ_NAME)
UVHS_FILELIST := $(UVHS_WORK_DIR)/rtl/filelist.f

UVHS_EXPORT_IP_FORCE ?= 0
UVHS_EXPORT_IP_JOBS := $(if $(strip $(VIVADO_JOBS)),$(VIVADO_JOBS),8)
UVHS_CPU_FREQ_HZ ?=
UVHS_LUT_FILL_RATE ?= $(if $(filter kmh,$(CPU)),70,)
UVHS_LUT6_FILL_RATE ?= $(if $(filter kmh,$(CPU)),35,)
UVHS_EXTRA_BLACKBOXES ?=
UVHS_FRONTEND_MAX_THREADS ?= 4
UVHS_FRONTEND_MAX_PROCESSES ?= 16
UVHS_PNR_MAX_THREADS ?= 8
UVHS_PNR_MAX_PROCESSES ?= 8
UVHS_PNR_BIT_THREADS ?= 8
UVHS_PNR_STRATEGY ?= auto
UVHS_PNR_EXPLORE ?= 1
UVHS_PNR_FPGAS ?=
UVHS_PNR_DUMP_PRE_WR_BIT ?= 0
UVHS_PNR_SKIP_UTIL ?= 0
UVHS_PNR_INCR ?= auto
UVHS_INCR_CACHE_DIR ?= $(HOME)/.cache/fpga_diff/incr-anchors
UVHS_INCR_CACHE_DIR_PATH := $(if $(strip $(UVHS_INCR_CACHE_DIR)),$(abspath $(UVHS_INCR_CACHE_DIR)))
UVHS_PNR_INCR_DCP ?=
UVHS_PNR_INCR_DCP_PATH := $(if $(strip $(UVHS_PNR_INCR_DCP)),$(abspath $(UVHS_PNR_INCR_DCP)))
UVHS_PNR_INCR_MODE ?= auto
UVHS_PNR_INCR_FPGA ?=
UVHS_PNR_GEN_ONLY ?= 0
UVHS_RAPIDWRIGHT ?= auto
UVHS_DFX ?= auto
ifeq ($(and $(filter 1,$(words $(UVHS_RAPIDWRIGHT))),$(filter auto on off,$(UVHS_RAPIDWRIGHT))),)
$(error UVHS_RAPIDWRIGHT must be auto, on, or off, got '$(UVHS_RAPIDWRIGHT)')
endif
ifeq ($(and $(filter 1,$(words $(UVHS_DFX))),$(filter auto on off,$(UVHS_DFX))),)
$(error UVHS_DFX must be auto, on, or off, got '$(UVHS_DFX)')
endif
ifeq ($(UVHS_DFX),on)
ifneq ($(UVHS_PLATFORM),VP1902)
$(error UVHS_DFX=on requires UVHS_PLATFORM=VP1902)
endif
ifeq ($(UVHS_RAPIDWRIGHT),on)
$(error UVHS_DFX=on conflicts with UVHS_RAPIDWRIGHT=on)
endif
ifeq ($(UVHS_PNR_GEN_ONLY),1)
$(error UVHS_DFX=on conflicts with UVHS_PNR_GEN_ONLY=1)
endif
endif
UVHS_BACKEND_SUCCESS_MARKER := $(if $(filter 1,$(UVHS_PNR_GEN_ONLY)),UVHS_PNR_GEN_SUCCESS,UVHS_BACKEND_SUCCESS)

UVHS_DDR_RTL_INST := fpga_top_debug.core_def.U_UVHS_UVW_AXI4_TO_DDR4
UVHS_RUNTIME_LIB_DIR := $(UVHS_WORK_DIR)/.uvhs-runtime-lib
UVHS_COMPAT_BIN := $(UVHS_WORK_DIR)/.uvhs-compat-bin
UVHS_RUNTIME_DB := $(UVHS_WORK_DIR)/hw.dat
UVHS_RUNTIME_WORK_DIR := $(UVHS_WORK_DIR)/runtime-work
UVHS_RUNTIME_COMMAND_FILE := $(UVHS_RUNTIME_WORK_DIR)/command.tcl
UVHS_RUNTIME_PID_FILE := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.pid
UVHS_RUNTIME_READY_FILE := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.ready
UVHS_RUNTIME_LOG := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.log
UVHS_RUNTIME_TIMEOUT ?= 600
# Leave empty by default so runtime_server.tcl reads hw.dat/fpga_diff_flash_fpga;
# set explicitly only to override the recorded Flash generalBus endpoint.
UVHS_FLASH_FPGA ?=
UVHS_FLASH_INSTANCE ?=
# Derive clk8_p from the sign-off clk5_p runtime frequency.
UVHS_TMCLK_CPU_RATIO ?= 50

UVHS_ILA_TIMEOUT ?= 60
UVHS_ILA_DEPTH ?= 1000000
UVHS_ILA_POSITION ?= 0
UVHS_ILA_CLOCK ?= clk5_p
UVHS_ILA_TRIGGER ?= $(UVHS_RUNTIME_DIR)/trigger.ini
# uv_shell writes UHD output below its project-local runtime work directory.
UVHS_ILA_OUTPUT_DIR := $(UVHS_RUNTIME_WORK_DIR)/UHD/uvhs_ila
UVHS_ILA_USDB := $(UVHS_ILA_OUTPUT_DIR)/UvData.usdb
UVHS_ILA_VCD := $(UVHS_ILA_OUTPUT_DIR)/UvData.vcd

UVHS_TOOL_ENV = \
	PATH="$$UV_ROOT/bin:$$UV_ROOT/lib/venv3.8/bin:$$UV_ROOT/lib/gcc10.3/bin:$$PATH:/sbin:/usr/sbin" \
	MAKEFLAGS="$${MAKEFLAGS:+$$MAKEFLAGS }SHELL=/bin/bash" \
	UVHS_PLATFORM="$(UVHS_PLATFORM)" \
	UVHS_RUNTIME_TO="$(UVHS_RUNTIME_TO)" \
	UVHS_CPU_FREQ_HZ="$(UVHS_CPU_FREQ_HZ)" \
	UVHS_RUNTIME_LIB_DIR="$(UVHS_RUNTIME_LIB_DIR)" \
	UVHS_COMPAT_BIN="$(UVHS_COMPAT_BIN)" \
	UVHS_TMCLK_CPU_RATIO="$(UVHS_TMCLK_CPU_RATIO)" \
	UVHS_FLASH_FPGA="$(UVHS_FLASH_FPGA)" \
	UVHS_FLASH_INSTANCE="$(UVHS_FLASH_INSTANCE)" \
	UVSHELL_EXEC_NAME="$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh"

UVHS_FLOW_ENV = \
	$(UVHS_TOOL_ENV) \
	UVHS_FLOW=1 \
	CPU="$(CPU)" \
	NO_DIFF="$(NO_DIFF)" \
	UVHS_VP1902_GLOBAL_CLOCKS="$(UVHS_VP1902_GLOBAL_CLOCKS)" \
	UVHS_PROBE_TCL="$(UVHS_PROBE_PATH)" \
	XDMA_LINK_WIDTH="$(XDMA_LINK_WIDTH)" \
	DIFFTEST_HOSTIF="$(DIFFTEST_HOSTIF)" \
	DIFFTEST_HOST_DEFINE="$(DIFFTEST_HOST_DEFINE)" \
	UVHS_KEEP_FPGAS="$(UVHS_KEEP_FPGAS)" \
	UVHS_LUT_FILL_RATE="$(UVHS_LUT_FILL_RATE)" \
	UVHS_LUT6_FILL_RATE="$(UVHS_LUT6_FILL_RATE)" \
	UVHS_EXTRA_BLACKBOXES="$(UVHS_EXTRA_BLACKBOXES)" \
	UVHS_FRONTEND_MAX_THREADS="$(UVHS_FRONTEND_MAX_THREADS)" \
	UVHS_FRONTEND_MAX_PROCESSES="$(UVHS_FRONTEND_MAX_PROCESSES)" \
	UVHS_PNR_MAX_THREADS="$(UVHS_PNR_MAX_THREADS)" \
	UVHS_PNR_MAX_PROCESSES="$(UVHS_PNR_MAX_PROCESSES)" \
	UVHS_PNR_BIT_THREADS="$(UVHS_PNR_BIT_THREADS)" \
	UVHS_PNR_STRATEGY="$(UVHS_PNR_STRATEGY)" \
	UVHS_PNR_EXPLORE="$(UVHS_PNR_EXPLORE)" \
	UVHS_PNR_FPGAS="$(UVHS_PNR_FPGAS)" \
	UVHS_PNR_DUMP_PRE_WR_BIT="$(UVHS_PNR_DUMP_PRE_WR_BIT)" \
	UVHS_PNR_SKIP_UTIL="$(UVHS_PNR_SKIP_UTIL)" \
	UVHS_PNR_INCR="$(UVHS_PNR_INCR)" \
	UVHS_INCR_CACHE_DIR="$(UVHS_INCR_CACHE_DIR_PATH)" \
	UVHS_PNR_INCR_DCP="$(UVHS_PNR_INCR_DCP_PATH)" \
	UVHS_PNR_INCR_MODE="$(UVHS_PNR_INCR_MODE)" \
	UVHS_PNR_INCR_FPGA="$(UVHS_PNR_INCR_FPGA)" \
	UVHS_PNR_GEN_ONLY="$(UVHS_PNR_GEN_ONLY)"

.PHONY: uvhs uvhs_project _uvhs_filelist uvhs_preflight uvhs_prepare \
	uvhs_frontend _uvhs_frontend_run uvhs_backend uvhs_clean uvhs_write_bitstream \
	uvhs_halt_soc uvhs_reset_cpu uvhs_write_ddr uvhs_write_flash \
	uvhs_ila_arm uvhs_ila_upload uvhs_vcd uvhs_ila_clear \
	uvhs_runtime_status uvhs_runtime_stop uvhs_bitstream \
	uvhs_stage_bitstream uvhs_host_env

# Validate host tools and external inputs before starting a multi-hour build.
uvhs_preflight: check_project_name
	@bash -c 'set -euo pipefail; \
		for variable in UV_ROOT UV_XILINX_VIVADO UV_LICENSE; do \
			[[ -n "$${!variable:-}" ]] || { echo "ERROR: $$variable is not set" >&2; exit 1; }; \
		done; \
		[[ -n "$(CPU)" ]] || { echo "ERROR: CPU is not set" >&2; exit 1; }; \
		if [[ "$(UVHS_PLATFORM)" == "VP1902" && "$(NO_DIFF)" != "1" && "$(DIFFTEST_HOSTIF)" == "XDMA" ]]; then \
			echo "ERROR: UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1" >&2; exit 1; \
		fi; \
		for command in bash python3 gzip ldconfig; do \
			PATH="$$PATH:/sbin:/usr/sbin" command -v "$$command" >/dev/null || { echo "ERROR: command not found: $$command" >&2; exit 1; }; \
		done; \
		for executable in \
			"$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" "$$UV_ROOT/bin/uv_shell_exec" \
			"$$UV_XILINX_VIVADO/bin/vivado" \
			"$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/shell_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/patched_vivado_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/prepare_ip.sh" \
			"$(UVHS_ROOT_DIR)/tools/update_core_flist.sh"; do \
			[[ -x "$$executable" ]] || { echo "ERROR: executable not found: $$executable" >&2; exit 1; }; \
		done; \
		for file in \
			"$(UVHS_COMPILATION_DIR)/anchor_manager.py" \
			"$(UVHS_COMPILATION_DIR)/patch_pnr_knobs.py" \
			"$(UVHS_COMPILATION_DIR)/vivado_pre_opt.tcl" \
			"$(UVHS_PLATFORM_DIR)/board.tcl" \
			"$(UVHS_PLATFORM_DIR)/assemble.tcl" \
			"$(UVHS_PLATFORM_DIR)/partition.tcl" \
			"$(UVHS_PLATFORM_DIR)/runtime.tcl" \
			"$(UVHS_PLATFORM_DIR)/prepare_ip.sh"; do \
			[[ -f "$$file" ]] || { echo "ERROR: file not found: $$file" >&2; exit 1; }; \
		done; \
		[[ -d "$(CORE_DIR)" ]] || { echo "ERROR: directory not found: $(CORE_DIR)" >&2; exit 1; }; \
		if [[ "$(UVHS_PLATFORM)" == "VP1902" ]]; then \
			if [[ "$(NO_DIFF)" != "1" && "$(DIFFTEST_HOSTIF)" == "GBUS" ]]; then \
				for file in \
					"$$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD/rtl/generalBD.v" \
					"$$UV_ROOT/platform/V1/Prototype/ips/gbd/prepare_ip.py"; do \
					[[ -f "$$file" ]] || { echo "ERROR: file not found: $$file" >&2; exit 1; }; \
				done; \
			fi; \
		else \
			for file in \
				"$(UVHS_PLATFORM_DIR)/assign_pin.tcl" \
				"$(UVHS_TEMPLATE_DIR)/Makefile" \
				"$(UVHS_TEMPLATE_DIR)/script/1B_4F_HGC_assemble.tcl"; do \
				[[ -f "$$file" ]] || { echo "ERROR: file not found: $$file" >&2; exit 1; }; \
			done; \
			for directory in "$(UVHS_TEMPLATE_DIR)/script" "$(UVHS_UVW_AXI4_TO_DDR4_SRC)"; do \
				[[ -d "$$directory" ]] || { echo "ERROR: directory not found: $$directory" >&2; exit 1; }; \
			done; \
		fi; \
		if [[ "$(UVHS_PNR_GEN_ONLY)" != 1 && -n "$(UVHS_PNR_INCR_DCP_PATH)" && ! -s "$(UVHS_PNR_INCR_DCP_PATH)" ]]; then \
			echo "ERROR: missing or empty incremental DCP: $(UVHS_PNR_INCR_DCP_PATH)" >&2; exit 1; \
		fi; \
		if [[ -n "$(UVHS_PROBE_PATH)" && ! -f "$(UVHS_PROBE_PATH)" ]]; then \
			echo "ERROR: UVHS probe script not found: $(UVHS_PROBE_PATH)" >&2; exit 1; \
		fi'

UVHS_PREPARE_IP_ARGS = \
	"$(UVHS_ROOT_DIR)" "$(UVHS_WORK_DIR)" "$(CORE_DIR)" \
	"$(UVHS_EXPORT_IP_JOBS)" "$(UVHS_EXPORT_IP_FORCE)" \
	"$(UVHS_UVW_AXI4_TO_DDR4_SRC)" "$(UVHS_DDR_AXI_WIDTH)" "$(DDR_ECC)"

uvhs_prepare: uvhs_preflight
	test -n "$(UVHS_WORK_DIR)"
	$(UVHS_FLOW_ENV) bash "$(UVHS_COMPILATION_DIR)/prepare_ip.sh" --check-stamp \
		$(UVHS_PREPARE_IP_ARGS)
	rm -rf "$(UVHS_WORK_DIR)/script"
	mkdir -p "$(UVHS_WORK_DIR)"
	mkdir -p "$(UVHS_COMPAT_BIN)"
	ln -sfn "$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
		"$(UVHS_COMPAT_BIN)/python"
	ln -sfn "$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
		"$(UVHS_COMPAT_BIN)/python3"
	if [ "$(UVHS_PLATFORM)" = "VP1902" ] || { [ "$(NO_DIFF)" != "1" ] && [ "$(DIFFTEST_HOSTIF)" = "GBUS" ]; }; then \
		ln -sfn "$(UVHS_COMPILATION_DIR)/shell_compat.sh" \
			"$(UVHS_COMPAT_BIN)/make"; \
	else \
		rm -f "$(UVHS_COMPAT_BIN)/make"; \
	fi
	if [ "$(UVHS_PLATFORM)" != "VP1902" ]; then \
		cp -a "$(UVHS_TEMPLATE_DIR)/script" "$(UVHS_WORK_DIR)/" && \
		cp -f "$(UVHS_TEMPLATE_DIR)/Makefile" "$(UVHS_WORK_DIR)/Makefile"; \
	else \
		rm -f "$(UVHS_WORK_DIR)/Makefile"; \
	fi
	mkdir -p "$(UVHS_WORK_DIR)/rtl/soc" "$(UVHS_WORK_DIR)/rtl/device/pcie"
	$(UVHS_FLOW_ENV) bash "$(UVHS_COMPILATION_DIR)/prepare_ip.sh" \
		$(UVHS_PREPARE_IP_ARGS)

define uvhs_update_filelist
	UVHS_PLATFORM="$(UVHS_PLATFORM)" NO_DIFF="$(NO_DIFF)" DIFFTEST_HOSTIF="$(DIFFTEST_HOSTIF)" \
		bash "$(UVHS_ROOT_DIR)/tools/update_core_flist.sh" uvhs \
		"$(CORE_DIR)" "$(UVHS_WORK_DIR)" "$(CPU)" "$(UVHS_FILELIST)" \
		-- $(RTL_INCLUDE)
endef

uvhs_project: uvhs_prepare
uvhs_project _uvhs_filelist:
	$(uvhs_update_filelist)

uvhs_frontend: uvhs_project
	$(MAKE) _uvhs_frontend_run FPGA_BACKEND=uvhs

_uvhs_frontend_run:
	bash -c 'set -euo pipefail; cd "$(UVHS_WORK_DIR)"; \
		$(UVHS_FLOW_ENV) \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" -bypass_vivado_version_check \
		-s "$(UVHS_COMPILATION_DIR)/frontend_run.tcl" < /dev/null |& tee frontend_run.log; \
		grep -Fxq UVHS_FRONTEND_SUCCESS frontend_run.log'

# Keep frontend and backend serialized even when the caller enables parallel make.
UVHS_RAPIDWRIGHT_RUN = $(UVHS_TOOL_ENV) python3 -B "$(RAPIDWRIGHT_DIR)/scripts/auto_reuse.py" run $(RAPIDWRIGHT_AUTO_ARGS)
ifeq ($(UVHS_PNR_GEN_ONLY),1)
uvhs: uvhs_frontend
	$(MAKE) uvhs_backend
else ifneq ($(and $(filter VP1902,$(UVHS_PLATFORM)),$(filter-out off,$(UVHS_DFX)),$(filter-out on,$(UVHS_RAPIDWRIGHT))),)
uvhs: uvhs_project
	$(UVHS_TOOL_ENV) python3 -B "$(DFX_DIR)/scripts/auto_dfx.py" run $(DFX_AUTO_ARGS)
else ifeq ($(UVHS_RAPIDWRIGHT),off)
uvhs: uvhs_frontend
	$(MAKE) uvhs_backend
else
uvhs: uvhs_project
	$(UVHS_RAPIDWRIGHT_RUN)
endif

.PHONY: _uvhs_after_dfx_fallback
_uvhs_after_dfx_fallback:
ifeq ($(UVHS_RAPIDWRIGHT),off)
	$(MAKE) _uvhs_frontend_run FPGA_BACKEND=uvhs
	$(MAKE) uvhs_backend FPGA_BACKEND=uvhs
else
	$(UVHS_RAPIDWRIGHT_RUN)
endif

define uvhs_require_backend
	@test "$(UVHS_PNR_GEN_ONLY)" != 1 || { \
		echo "ERROR: $@ cannot run with UVHS_PNR_GEN_ONLY=1" >&2; exit 1; \
	}
	@test -f "$(UVHS_WORK_DIR)/backend_run.log" && \
		grep -Fxq UVHS_BACKEND_SUCCESS "$(UVHS_WORK_DIR)/backend_run.log" || { \
		echo "ERROR: $@ requires UVHS_BACKEND_SUCCESS in backend_run.log" >&2; exit 1; \
	}
endef

ifneq ($(UVHS_PNR_GEN_ONLY),1)
uvhs_bitstream: uvhs
endif
uvhs_bitstream:
	$(uvhs_require_backend)

uvhs_backend:
	bash -c 'set -euo pipefail; cd "$(UVHS_WORK_DIR)"; \
		$(UVHS_FLOW_ENV) \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" -bypass_vivado_version_check \
		-s "$(UVHS_COMPILATION_DIR)/backend_run.tcl" < /dev/null |& tee backend_run.log; \
		grep -Fxq "$(UVHS_BACKEND_SUCCESS_MARKER)" backend_run.log; \
		if [[ "$(UVHS_PLATFORM)" == VU19P && "$(UVHS_PNR_GEN_ONLY)" != 1 && \
		      "$(UVHS_PNR_INCR)" == auto && -z "$(UVHS_PNR_INCR_DCP_PATH)" && -n "$(UVHS_INCR_CACHE_DIR_PATH)" ]]; then \
			$(UVHS_FLOW_ENV) python3 -B "$(UVHS_COMPILATION_DIR)/anchor_manager.py" auto-promote \
				--cache-dir "$(UVHS_INCR_CACHE_DIR_PATH)" --pnr-dir hw.dat/Compile/PnR \
				--design "$(CPU)" --platform "$(UVHS_PLATFORM_SLUG)" || echo "INFO: skipping incremental cache update"; \
		fi'

# The process that downloads the database must retain its runtime ownership.
uvhs_write_bitstream:
	test -d "$(UVHS_RUNTIME_DB)"
	test -f "$(UVHS_RUNTIME_DIR)/runtime_server.tcl"
	test -x "$(UVHS_RUNTIME_DIR)/runtime_session.sh"
	mkdir -p "$(UVHS_RUNTIME_WORK_DIR)"
	$(UVHS_TOOL_ENV) UVHS_DB_PATH="$(UVHS_RUNTIME_DB)" \
	UVHS_RUNTIME_WORK_DIR="$(UVHS_RUNTIME_WORK_DIR)" \
	UVHS_COMMAND_FILE="$(UVHS_RUNTIME_COMMAND_FILE)" \
	UVHS_RUNTIME_READY_FILE="$(UVHS_RUNTIME_READY_FILE)" \
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" start \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)" \
		"$(UVHS_RUNTIME_LOG)" "$(UVHS_RUNTIME_COMMAND_FILE)" \
		"$(UVHS_RUNTIME_TIMEOUT)" \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" $(UVHS_RT_SHELL_ARGS) \
		"$(UVHS_RUNTIME_WORK_DIR)" \
		-script "$(UVHS_RUNTIME_DIR)/runtime_server.tcl"

uvhs_runtime_status:
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)"
	@echo "UVHS_RUNTIME_LOG=$(UVHS_RUNTIME_LOG)"

define uvhs_runtime_command
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)"
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" enqueue \
		"$(UVHS_RUNTIME_COMMAND_FILE)" "$(UVHS_RUNTIME_TIMEOUT)" $(1)
endef

uvhs_halt_soc:
	$(call uvhs_runtime_command,halt_soc)

uvhs_reset_cpu:
	$(call uvhs_runtime_command,reset_cpu)

uvhs_write_ddr:
	test -f "$(WORKLOAD)"
	$(call uvhs_runtime_command,write_ddr "$(abspath $(WORKLOAD))" "$(UVHS_DDR_RTL_INST)" "$(UVHS_DDR_AXI_WIDTH)")

uvhs_write_flash:
	test -f "$(WORKLOAD)"
	$(call uvhs_runtime_command,write_flash "$(abspath $(WORKLOAD))" 0x0 0x8000$(if $(strip $(UVHS_FLASH_INSTANCE)), "$(UVHS_FLASH_INSTANCE)",))

uvhs_stage_bitstream:
	$(uvhs_require_backend)
	@test -n "$(FPGA_BIT_ARTIFACT_DIR)" && test "$(FPGA_BIT_ARTIFACT_DIR)" != "/" || { \
		echo "ERROR: please set a safe FPGA_BIT_ARTIFACT_DIR=..." >&2; exit 2; \
	}
	@test -d "$(UVHS_RUNTIME_DB)"
	@mkdir -p "$(FPGA_BIT_ARTIFACT_DIR)/runtime"
	@test ! -e "$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)" || { \
		echo "ERROR: runtime artifact already exists; clean the bit archive first" >&2; exit 2; \
	}
	@mkdir -p "$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)"
	@cp -a --reflink=auto "$(UVHS_RUNTIME_DB)" \
		"$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)/"
	@echo "FPGA_RUNTIME_ARTIFACT=$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)"
	@echo "FPGA_RUNTIME_DEST=env-scripts/fpga_diff/$(PRJ_NAME)"

uvhs_ila_arm:
	test -f "$(UVHS_ILA_TRIGGER)"
	$(call uvhs_runtime_command,ila_arm \
		"$(abspath $(UVHS_ILA_TRIGGER))" "$(UVHS_ILA_POSITION)" \
		"$(UVHS_ILA_CLOCK)")

uvhs_ila_upload:
	$(call uvhs_runtime_command,ila_upload uvhs_ila \
		"$(UVHS_ILA_TIMEOUT)" "$(UVHS_ILA_DEPTH)" \
		"$(UVHS_ILA_CLOCK)")
	test -s "$(UVHS_ILA_USDB)"
	$(MAKE) uvhs_vcd
	@echo "UVHS_ILA_USDB=$(UVHS_ILA_USDB)"

# Print sourceable ILA/DDR hooks, then optionally establish the UART bridge.
uvhs_host_env:
	@FPGA_RUNTIME="$(FPGA_RUNTIME)" \
		REMOTE_ENV="$(REMOTE_ENV)" CPU="$(CPU)" SUFFIX="$(SUFFIX)" \
		WORKLOAD="$(WORKLOAD)" \
		UVHS_ILA_TRIGGER="$(UVHS_ILA_TRIGGER)" \
		UVHS_ILA_POSITION="$(UVHS_ILA_POSITION)" \
		UVHS_ILA_CLOCK="$(UVHS_ILA_CLOCK)" \
		UVHS_ILA_TIMEOUT="$(UVHS_ILA_TIMEOUT)" \
		UVHS_ILA_DEPTH="$(UVHS_ILA_DEPTH)" \
		bash "$(UVHS_RUNTIME_DIR)/ila_host_env.sh"
	@if [ "$(UVHS_EFFECTIVE_BIND_UART)" = 1 ]; then \
		FPGA_RUNTIME="$(FPGA_RUNTIME)" REMOTE_ENV="$(REMOTE_ENV)" \
			bash "$(UVHS_RUNTIME_DIR)/bind_uart.sh"; \
	fi

uvhs_vcd:
	test -s "$(UVHS_ILA_USDB)"
	rm -f "$(UVHS_ILA_VCD)"
	@bash -c 'set -euo pipefail; \
		usdb2vcd=""; \
		for cand in "$$UV_ROOT/uvd/uvs/bin/usdb2vcd" "$$UV_ROOT/bin/usdb2vcd"; do \
			if [[ -x "$$cand" ]]; then usdb2vcd="$$cand"; break; fi; \
		done; \
		[[ -n "$$usdb2vcd" ]] || { echo "ERROR: usdb2vcd not found under $$UV_ROOT/uvd or $$UV_ROOT/bin" >&2; exit 1; }; \
		$(UVHS_TOOL_ENV) "$$usdb2vcd" -i "$(UVHS_ILA_USDB)" -o "$(UVHS_ILA_VCD)"'
	test -s "$(UVHS_ILA_VCD)"
	@echo "UVHS_ILA_VCD=$(UVHS_ILA_VCD)"

uvhs_ila_clear:
	$(call uvhs_runtime_command,ila_clear)

uvhs_runtime_stop:
	$(call uvhs_runtime_command,stop)
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" wait \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)" \
		"$(UVHS_RUNTIME_COMMAND_FILE)" "$(UVHS_RUNTIME_TIMEOUT)"

uvhs_clean: check_project_name
	@! bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" >/dev/null 2>&1 || \
		{ echo "ERROR: stop the UVHS runtime before cleaning" >&2; exit 1; }
	test -n "$(UVHS_WORK_DIR)"
	rm -rf "$(UVHS_WORK_DIR)"

include $(UVHS_ROOT_DIR)/uvhs/rapidwright/rapidwright.mk
include $(UVHS_ROOT_DIR)/uvhs/dfx/dfx.mk
