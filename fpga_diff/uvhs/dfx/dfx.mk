# VP1902 partitioned implementation and automatic Abstract Shell reuse.
DFX_DIR := $(UVHS_ROOT_DIR)/uvhs/dfx
DFX_CACHE_DIR ?= $(HOME)/.cache/fpga_diff/vp1902-dfx
DFX_VIVADO ?= $(if $(and $(UV_ROOT),$(wildcard $(UV_ROOT)/bin/patched_vivado)),$(UVHS_COMPILATION_DIR)/patched_vivado_compat.sh,$(if $(UV_XILINX_VIVADO),$(UV_XILINX_VIVADO)/bin/vivado,vivado))
DFX_VIVADO_CMD = $(if $(findstring /,$(DFX_VIVADO)),$(abspath $(DFX_VIVADO)),$(DFX_VIVADO))
DFX_PART ?= xcvp1902-vsva6865-2MP-e-S
DFX_THREADS ?= $(if $(strip $(VIVADO_JOBS)),$(VIVADO_JOBS),8)
DFX_AUTO_SLR := $(DFX_SLR)
DFX_SLR ?= 1
DFX_STRATEGY ?= Strategy_uv_high_fanout_explore
DFX_PR_VERIFY ?= 1
DFX_SKIP_BITSTREAM ?= 0

# The top-level Makefile sets PRJ_NAME even when CPU is empty.
ifneq ($(strip $(CPU)),)
DFX_ROOT ?= $(if $(and $(strip $(ENV_SCRIPTS_HOME)),$(strip $(PRJ_NAME))),$(UVHS_WORK_DIR)/dfx,)
endif
# Automatic builds derive the slot from UVHS_KEEP_FPGAS unless explicitly set.
DFX_AUTO_SLOT := $(DFX_SLOT)
DFX_SLOT ?= B0.F3
DFX_SLOT_DIR ?= $(UVHS_WORK_DIR)/hw.dat/Compile/PnR/$(subst .,/,$(DFX_SLOT))/vivado/Rundir/$(DFX_STRATEGY)
DFX_RTL_DIR ?= $(CORE_DIR)/rtl
DFX_OUT_PREFIX ?= $(DFX_ROOT)/ooc/$(DFX_RP_MOD)
DFX_RM_DCP ?= $(DFX_OUT_PREFIX)_synth.dcp
DFX_PARENT_DIR ?= $(DFX_ROOT)/parent
DFX_SHELL_DIR ?= $(DFX_ROOT)/shells
DFX_ABS_DIR ?= $(DFX_ROOT)/abs
DFX_LOCKED_DIR ?= $(DFX_ROOT)/locked
DFX_SIGNOFF_SLOTS ?= $(DFX_SLOT)=$(DFX_ABS_DIR)
DFX_SIGNOFF_DIR ?= $(DFX_ROOT)/signoff
DFX_SIGNOFF_PROJECT_DIR ?= $(UVHS_WORK_DIR)

DFX_AUTO_ARGS = \
	--mode "$(UVHS_DFX)" --make "$(MAKE)" --fpga-diff-dir "$(UVHS_ROOT_DIR)" \
	--work-dir "$(UVHS_WORK_DIR)" --core-dir "$(CORE_DIR)" --filelist "$(UVHS_FILELIST)" --cpu "$(CPU)" \
	--platform "$(UVHS_PLATFORM_SLUG)" --keep-fpgas "$(UVHS_KEEP_FPGAS)" --part "$(DFX_PART)" \
	--slot "$(DFX_AUTO_SLOT)" --strategy "$(DFX_STRATEGY)" --slr "$(DFX_AUTO_SLR)" \
	--rp-mod "$(DFX_RP_MOD)" --rp-cell "$(DFX_RP_CELL)" --module-file "$(DFX_MODULE_FILE)" \
	--pblock-range "$(DFX_PBLOCK_RANGE)" --ooc-filelist "$(DFX_FILELIST)" --extra-rtl "$(DFX_EXTRA_RTL)" \
	--cache-dir "$(if $(strip $(DFX_CACHE_DIR)),$(abspath $(DFX_CACHE_DIR)))" \
	--vivado "$(DFX_VIVADO_CMD)" --threads "$(DFX_THREADS)" --pr-verify "$(DFX_PR_VERIFY)" \
	--skip-bitstream "$(DFX_SKIP_BITSTREAM)" --probe-tcl "$(UVHS_PROBE_PATH)" --no-diff "$(NO_DIFF)" \
	--hostif "$(DIFFTEST_HOSTIF)" --ddr-ecc "$(DDR_ECC)" --cpu-freq-hz "$(UVHS_CPU_FREQ_HZ)" \
	--lut-fill-rate "$(UVHS_LUT_FILL_RATE)" --lut6-fill-rate "$(UVHS_LUT6_FILL_RATE)" \
	--global-clocks "$(UVHS_VP1902_GLOBAL_CLOCKS)" --extra-blackboxes "$(UVHS_EXTRA_BLACKBOXES)" \
	--rapidwright-mode "$(UVHS_RAPIDWRIGHT)" \
	--pnr-gen-only "$(UVHS_PNR_GEN_ONLY)" --incr-dcp "$(UVHS_PNR_INCR_DCP_PATH)" \
	--incr-mode "$(UVHS_PNR_INCR_MODE)" --pnr-fpgas "$(UVHS_PNR_FPGAS)"

.PHONY: dfx_check_root uvhs_dfx_plan uvhs_dfx_stub uvhs_dfx_ooc uvhs_dfx_parent uvhs_dfx_export \
	uvhs_dfx_abs uvhs_dfx_locked uvhs_dfx_signoff

uvhs_dfx_plan: uvhs_project
	$(UVHS_TOOL_ENV) python3 -B "$(DFX_DIR)/scripts/auto_dfx.py" plan $(DFX_AUTO_ARGS)

dfx_check_root:
	@test -n "$(strip $(DFX_ROOT))" || { echo "ERROR: set CPU or DFX_ROOT" >&2; exit 2; }

define dfx_vivado
mkdir -p "$(2)" && cd "$(2)" && \
	"$(DFX_VIVADO_CMD)" -mode batch -nojournal -log "$(abspath $(2))/$(or $(3),vivado).log" \
	-source "$(DFX_DIR)/tcl/$(1).tcl" -tclargs --threads "$(DFX_THREADS)"
endef

DFX_IMAGE_ARGS = --slot-dir "$(abspath $(DFX_SLOT_DIR))" --skip-bitstream "$(DFX_SKIP_BITSTREAM)"
DFX_CHILD_ARGS = --parent-dir "$(abspath $(DFX_PARENT_DIR))" --shell-dir "$(abspath $(DFX_SHELL_DIR))"

uvhs_dfx_stub: dfx_check_root
	python3 "$(DFX_DIR)/scripts/make_rp_stub.py" --core-dir "$(CORE_DIR)" \
		--out-dir "$(DFX_ROOT)/stub" --module "$(DFX_RP_MOD)" \
		$(if $(DFX_MODULE_FILE),--module-file "$(DFX_MODULE_FILE)")

uvhs_dfx_ooc: dfx_check_root
	$(call dfx_vivado,ooc_synth_rp,$(dir $(DFX_OUT_PREFIX)),$(notdir $(DFX_OUT_PREFIX))) \
		--rtl-dir "$(abspath $(DFX_RTL_DIR))" --top "$(DFX_RP_MOD)" \
		--out-prefix "$(abspath $(DFX_OUT_PREFIX))" --part "$(DFX_PART)" \
		$(if $(DFX_FILELIST),--filelist "$(abspath $(DFX_FILELIST))") \
		$(foreach f,$(DFX_EXTRA_RTL),--extra-rtl "$(abspath $(f))")

uvhs_dfx_parent: dfx_check_root
	rm -rf "$(DFX_PARENT_DIR)/bitstream" "$(DFX_PARENT_DIR)/bitstream.staging" \
		"$(DFX_PARENT_DIR)/parent_routed.dcp" "$(DFX_PARENT_DIR)/rp_cell.txt"
	$(call dfx_vivado,dfx_parent,$(DFX_PARENT_DIR)) $(DFX_IMAGE_ARGS) \
		--out-dir "$(abspath $(DFX_PARENT_DIR))" --part "$(DFX_PART)" \
		--rm-dcp "$(abspath $(DFX_RM_DCP))" --rp-mod "$(DFX_RP_MOD)" \
		--pblock-range "$(DFX_PBLOCK_RANGE)" --slr "$(DFX_SLR)" \
		$(if $(DFX_RP_CELL),--rp-cell "$(DFX_RP_CELL)")

uvhs_dfx_export: dfx_check_root
	$(call dfx_vivado,dfx_export_shells,$(DFX_SHELL_DIR),static) --mode static \
		--parent-dir "$(abspath $(DFX_PARENT_DIR))" --out-dir "$(abspath $(DFX_SHELL_DIR))"
	$(call dfx_vivado,dfx_export_shells,$(DFX_SHELL_DIR),abstract) --mode abstract \
		--parent-dir "$(abspath $(DFX_PARENT_DIR))" --out-dir "$(abspath $(DFX_SHELL_DIR))"

uvhs_dfx_abs: dfx_check_root
	rm -rf "$(DFX_ABS_DIR)/bitstream" "$(DFX_ABS_DIR)/bitstream.staging" \
		"$(DFX_ABS_DIR)/child_routed.dcp" "$(DFX_ABS_DIR)/rp/rm_routed.dcp"
	$(call dfx_vivado,dfx_child_abs_pnr,$(DFX_ABS_DIR)/rp) $(DFX_CHILD_ARGS) \
		--rm-dcp "$(abspath $(DFX_RM_DCP))" --out-dir "$(abspath $(DFX_ABS_DIR))/rp"
	$(call dfx_vivado,dfx_child_abs_reassemble,$(DFX_ABS_DIR)) $(DFX_CHILD_ARGS) \
		--out-dir "$(abspath $(DFX_ABS_DIR))" $(DFX_IMAGE_ARGS) --pr-verify "$(DFX_PR_VERIFY)"

uvhs_dfx_locked: dfx_check_root
	rm -rf "$(DFX_LOCKED_DIR)/bitstream" "$(DFX_LOCKED_DIR)/bitstream.staging" \
		"$(DFX_LOCKED_DIR)/child_routed.dcp"
	$(call dfx_vivado,dfx_child_locked,$(DFX_LOCKED_DIR)) $(DFX_CHILD_ARGS) \
		--rm-dcp "$(abspath $(DFX_RM_DCP))" --out-dir "$(abspath $(DFX_LOCKED_DIR))" \
		$(DFX_IMAGE_ARGS) --pr-verify "$(DFX_PR_VERIFY)"

uvhs_dfx_signoff: dfx_check_root
	VIVADO_BIN="$(DFX_VIVADO_CMD)" bash "$(UVHS_ROOT_DIR)/uvhs/rapidwright/scripts/run_signoff.sh" \
		--project-dir "$(abspath $(DFX_SIGNOFF_PROJECT_DIR))" --work-dir "$(abspath $(DFX_SIGNOFF_DIR))" \
		--platform V1 --strategy "$(DFX_STRATEGY)" --threads "$(DFX_THREADS)" \
		$(foreach s,$(DFX_SIGNOFF_SLOTS),--slot "$(s)")
