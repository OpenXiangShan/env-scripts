# UVHS RapidWright core implementation, relocation, and shell PnR.
RAPIDWRIGHT_DIR := $(UVHS_ROOT_DIR)/uvhs/rapidwright

RAPIDWRIGHT_VERSION := v2026.2.0-beta
RAPIDWRIGHT_HOME ?= $(HOME)/.cache/rapidwright/$(RAPIDWRIGHT_VERSION)
RAPIDWRIGHT_JAR ?= $(RAPIDWRIGHT_HOME)/rapidwright-2026.2.0-standalone-lin64.jar
RAPIDWRIGHT_JAVA ?= java
RAPIDWRIGHT_JAVA_XMX ?= 16g
RAPIDWRIGHT_WITH_DATA ?= 0

RAPIDWRIGHT_VIVADO ?= $(if $(UV_XILINX_VIVADO),$(UV_XILINX_VIVADO)/bin/vivado,vivado)
ifeq ($(UVHS_PLATFORM),VP1902)
RAPIDWRIGHT_PART ?= xcvp1902-vsva6865-2MP-e-S
RAPIDWRIGHT_SIGNOFF_PLATFORM ?= V1
else
RAPIDWRIGHT_PART ?= xcvu19p-fsva3824-2-e
RAPIDWRIGHT_SIGNOFF_PLATFORM ?= U2
endif
RAPIDWRIGHT_THREADS ?= $(if $(strip $(VIVADO_JOBS)),$(VIVADO_JOBS),8)

RAPIDWRIGHT_OOC_CACHE_DIR ?= $(HOME)/.cache/fpga_diff/rapidwright-ooc
RAPIDWRIGHT_AUTO_CONFIG ?=
RAPIDWRIGHT_CORE_MODULE ?=
RAPIDWRIGHT_OOC_CONTAIN_ROUTING ?=
RAPIDWRIGHT_OOC_ALLOW_INTERNAL_BUFG ?=
RAPIDWRIGHT_OOC_HOLD_UNCERTAINTY ?=
RAPIDWRIGHT_CONTAIN_ROUTING ?= 0
RAPIDWRIGHT_HOLDFIX_ITERS ?= 3
RAPIDWRIGHT_SKIP_BITSTREAM ?= 0
RAPIDWRIGHT_ALLOW_UNPROBED_DELTAS ?= 0

RAPIDWRIGHT_SIGNOFF_PROJECT_DIR ?= $(UVHS_WORK_DIR)
RAPIDWRIGHT_SIGNOFF_STRATEGY ?= Strategy_uv_placer_balance_slrs
RAPIDWRIGHT_SIGNOFF_PARALLEL ?= 0

RAPIDWRIGHT_AUTO_ARGS = \
	--mode "$(UVHS_RAPIDWRIGHT)" --make "$(MAKE)" --fpga-diff-dir "$(UVHS_ROOT_DIR)" \
	--work-dir "$(UVHS_WORK_DIR)" --filelist "$(UVHS_FILELIST)" --cpu "$(CPU)" \
	--platform "$(UVHS_PLATFORM_SLUG)" --keep-fpgas "$(UVHS_KEEP_FPGAS)" --part "$(RAPIDWRIGHT_PART)" \
	--signoff-platform "$(RAPIDWRIGHT_SIGNOFF_PLATFORM)" --strategy "$(RAPIDWRIGHT_SIGNOFF_STRATEGY)" \
	--cache-dir "$(if $(strip $(RAPIDWRIGHT_OOC_CACHE_DIR)),$(abspath $(RAPIDWRIGHT_OOC_CACHE_DIR)))" \
	--jar "$(if $(strip $(RAPIDWRIGHT_JAR)),$(abspath $(RAPIDWRIGHT_JAR)))" \
	--java "$(RAPIDWRIGHT_JAVA)" --java-xmx "$(RAPIDWRIGHT_JAVA_XMX)" \
	--rapidwright-home "$(if $(strip $(RAPIDWRIGHT_HOME)),$(abspath $(RAPIDWRIGHT_HOME)))" \
	--vivado "$(RAPIDWRIGHT_VIVADO)" --threads "$(RAPIDWRIGHT_THREADS)" --parallel "$(RAPIDWRIGHT_SIGNOFF_PARALLEL)" \
	--core-module "$(RAPIDWRIGHT_CORE_MODULE)" \
	--config "$(if $(strip $(RAPIDWRIGHT_AUTO_CONFIG)),$(abspath $(RAPIDWRIGHT_AUTO_CONFIG)))" \
	--ooc-pblocks "$(RAPIDWRIGHT_OOC_PBLOCKS)" \
	--ooc-constraints "$(foreach cf,$(RAPIDWRIGHT_OOC_CONSTRAINTS),$(abspath $(cf)))" \
	--ooc-contain-routing "$(RAPIDWRIGHT_OOC_CONTAIN_ROUTING)" \
	--ooc-allow-internal-bufg "$(RAPIDWRIGHT_OOC_ALLOW_INTERNAL_BUFG)" \
	--ooc-hold-uncertainty "$(RAPIDWRIGHT_OOC_HOLD_UNCERTAINTY)" \
	--slot-contain-routing "$(RAPIDWRIGHT_CONTAIN_ROUTING)" --holdfix-iters "$(RAPIDWRIGHT_HOLDFIX_ITERS)" \
	--allow-unprobed-deltas "$(RAPIDWRIGHT_ALLOW_UNPROBED_DELTAS)" --init-patches "$(RAPIDWRIGHT_INIT_PATCHES)" \
	--extra-blackboxes "$(UVHS_EXTRA_BLACKBOXES)" --pnr-gen-only "$(UVHS_PNR_GEN_ONLY)" \
	--incr-dcp "$(UVHS_PNR_INCR_DCP_PATH)" --incr-mode "$(UVHS_PNR_INCR_MODE)" --pnr-fpgas "$(UVHS_PNR_FPGAS)"

.PHONY: uvhs_rapidwright_plan uvhs_rapidwright_fetch uvhs_rapidwright_check_reloc uvhs_rapidwright_ooc \
	uvhs_rapidwright_canonical uvhs_rapidwright_stitch uvhs_rapidwright_pnr \
	uvhs_rapidwright_audit uvhs_rapidwright_signoff

define rapidwright_java
@test -f "$(RAPIDWRIGHT_JAR)" || { echo "ERROR: RAPIDWRIGHT_JAR missing (run uvhs_rapidwright_fetch): $(RAPIDWRIGHT_JAR)" >&2; exit 2; }
RAPIDWRIGHT_PATH="$(RAPIDWRIGHT_HOME)" "$(RAPIDWRIGHT_JAVA)" -Xmx$(RAPIDWRIGHT_JAVA_XMX) \
	-cp "$(RAPIDWRIGHT_JAR)" "$(RAPIDWRIGHT_DIR)/java/$(1).java"
endef

uvhs_rapidwright_plan: uvhs_project
	$(UVHS_TOOL_ENV) python3 -B "$(RAPIDWRIGHT_DIR)/scripts/auto_reuse.py" plan $(RAPIDWRIGHT_AUTO_ARGS)

uvhs_rapidwright_fetch:
	python3 "$(RAPIDWRIGHT_DIR)/scripts/fetch_rapidwright.py" \
		--dest "$(RAPIDWRIGHT_HOME)" \
		$(if $(filter 1,$(RAPIDWRIGHT_WITH_DATA)),--with-data,)

uvhs_rapidwright_check_reloc:
	@test -f "$(RAPIDWRIGHT_CORE_DCP)" || { echo "ERROR: set RAPIDWRIGHT_CORE_DCP=<core.dcp>" >&2; exit 2; }
	$(call rapidwright_java,RelocateStitch) \
		--check-reloc --core-dcp "$(RAPIDWRIGHT_CORE_DCP)" \
		$(if $(strip $(RAPIDWRIGHT_CORE_EDF)),--core-edf "$(RAPIDWRIGHT_CORE_EDF)",)

uvhs_rapidwright_ooc:
	@test -f "$(RAPIDWRIGHT_OOC_IN_DCP)" || { echo "ERROR: set RAPIDWRIGHT_OOC_IN_DCP=<synth.dcp>" >&2; exit 2; }
	@test -n "$(RAPIDWRIGHT_OOC_OUT_DIR)" || { echo "ERROR: set RAPIDWRIGHT_OOC_OUT_DIR=<dir>" >&2; exit 2; }
	@test -n "$(strip $(RAPIDWRIGHT_OOC_PBLOCKS))" || { echo "ERROR: set RAPIDWRIGHT_OOC_PBLOCKS=<CLOCKREGION_...>" >&2; exit 2; }
	mkdir -p "$(RAPIDWRIGHT_OOC_OUT_DIR)"
	"$(RAPIDWRIGHT_VIVADO)" -mode batch -nojournal -log "$(RAPIDWRIGHT_OOC_OUT_DIR)/ooc.log" \
		-source "$(RAPIDWRIGHT_DIR)/tcl/ooc_core.tcl" -tclargs \
		--in-dcp "$(abspath $(RAPIDWRIGHT_OOC_IN_DCP))" \
		--out-dir "$(abspath $(RAPIDWRIGHT_OOC_OUT_DIR))" \
		--contain-routing "$(or $(RAPIDWRIGHT_OOC_CONTAIN_ROUTING),1)" \
		$(if $(strip $(RAPIDWRIGHT_OOC_ALLOW_INTERNAL_BUFG)),--allow-internal-bufg "$(RAPIDWRIGHT_OOC_ALLOW_INTERNAL_BUFG)") \
		$(if $(strip $(RAPIDWRIGHT_OOC_HOLD_UNCERTAINTY)),--hold-uncertainty "$(RAPIDWRIGHT_OOC_HOLD_UNCERTAINTY)") \
		--threads "$(RAPIDWRIGHT_THREADS)" \
		$(foreach pb,$(RAPIDWRIGHT_OOC_PBLOCKS),--pblock "$(pb)") \
		$(foreach cf,$(RAPIDWRIGHT_OOC_CONSTRAINTS),--constraints "$(abspath $(cf))")

uvhs_rapidwright_canonical:
	@test -f "$(RAPIDWRIGHT_SHELL_EDIF)" || { echo "ERROR: set RAPIDWRIGHT_SHELL_EDIF=<MOD.edif[.gz]>" >&2; exit 2; }
	@test -n "$(RAPIDWRIGHT_SHELL_TOP)" && test -n "$(RAPIDWRIGHT_SHELL_DIR)" && test -n "$(strip $(RAPIDWRIGHT_SOCKETS))" || { \
		echo "ERROR: set RAPIDWRIGHT_SHELL_TOP, RAPIDWRIGHT_SHELL_DIR, and RAPIDWRIGHT_SOCKETS" >&2; exit 2; \
	}
	mkdir -p "$(RAPIDWRIGHT_SHELL_DIR)"
	"$(RAPIDWRIGHT_VIVADO)" -mode batch -nojournal -log "$(RAPIDWRIGHT_SHELL_DIR)/canonical.log" \
		-source "$(RAPIDWRIGHT_DIR)/tcl/canonical_shell.tcl" -tclargs \
		--edif "$(abspath $(RAPIDWRIGHT_SHELL_EDIF))" \
		--part "$(RAPIDWRIGHT_PART)" \
		--top "$(RAPIDWRIGHT_SHELL_TOP)" \
		--out-dir "$(abspath $(RAPIDWRIGHT_SHELL_DIR))" \
		--threads "$(RAPIDWRIGHT_THREADS)" \
		$(foreach s,$(RAPIDWRIGHT_SOCKETS),--socket "$(s)")

uvhs_rapidwright_stitch:
	@test -n "$(RAPIDWRIGHT_SHELL_DIR)" && test -f "$(RAPIDWRIGHT_CORE_DCP)" \
		&& test -n "$(strip $(RAPIDWRIGHT_INSTS))" && test -n "$(RAPIDWRIGHT_STITCHED_DCP)" || { \
		echo "ERROR: set RAPIDWRIGHT_SHELL_DIR, RAPIDWRIGHT_CORE_DCP, RAPIDWRIGHT_INSTS, and RAPIDWRIGHT_STITCHED_DCP" >&2; exit 2; \
	}
	$(call rapidwright_java,RelocateStitch) \
		--shell-dcp "$(RAPIDWRIGHT_SHELL_DIR)/shell.dcp" \
		$(if $(wildcard $(RAPIDWRIGHT_SHELL_DIR)/shell.edf),--shell-edf "$(RAPIDWRIGHT_SHELL_DIR)/shell.edf",) \
		--core-dcp "$(RAPIDWRIGHT_CORE_DCP)" \
		$(if $(strip $(RAPIDWRIGHT_CORE_EDF)),--core-edf "$(RAPIDWRIGHT_CORE_EDF)",) \
		--out-dcp "$(RAPIDWRIGHT_STITCHED_DCP)" \
		$(foreach inst,$(RAPIDWRIGHT_INSTS),--inst "$(inst)") \
		$(foreach patch,$(RAPIDWRIGHT_INIT_PATCHES),--init-patch "$(patch)") \
		$(if $(strip $(RAPIDWRIGHT_STITCH_MANIFEST)),--manifest "$(RAPIDWRIGHT_STITCH_MANIFEST)",) \
		$(if $(strip $(RAPIDWRIGHT_STITCH_REPORT)),--report "$(RAPIDWRIGHT_STITCH_REPORT)",)

uvhs_rapidwright_pnr:
	@test -d "$(RAPIDWRIGHT_SLOT_FILE_DIR)" && test -f "$(RAPIDWRIGHT_STITCHED_DCP)" && test -n "$(RAPIDWRIGHT_SLOT_RUN_DIR)" \
		&& test -n "$(RAPIDWRIGHT_SHELL_TOP)" && test -n "$(RAPIDWRIGHT_SLOT_FPGA)" && test -n "$(strip $(RAPIDWRIGHT_SLOT_CORES))" || { \
		echo "ERROR: set RAPIDWRIGHT_SLOT_FILE_DIR, RAPIDWRIGHT_STITCHED_DCP, RAPIDWRIGHT_SLOT_RUN_DIR," \
			"RAPIDWRIGHT_SHELL_TOP, RAPIDWRIGHT_SLOT_FPGA, and RAPIDWRIGHT_SLOT_CORES" >&2; exit 2; \
	}
	mkdir -p "$(RAPIDWRIGHT_SLOT_RUN_DIR)"
	"$(RAPIDWRIGHT_VIVADO)" -mode batch -nojournal -log "$(RAPIDWRIGHT_SLOT_RUN_DIR)/vivado.log" \
		-source "$(RAPIDWRIGHT_DIR)/tcl/finish_slot_pnr.tcl" -tclargs \
		--file-dir "$(abspath $(RAPIDWRIGHT_SLOT_FILE_DIR))" \
		--stitched-dcp "$(abspath $(RAPIDWRIGHT_STITCHED_DCP))" \
		--run-dir "$(abspath $(RAPIDWRIGHT_SLOT_RUN_DIR))" \
		--top "$(RAPIDWRIGHT_SHELL_TOP)" \
		--fpga "$(RAPIDWRIGHT_SLOT_FPGA)" \
		--part "$(RAPIDWRIGHT_PART)" \
		--contain-routing "$(RAPIDWRIGHT_CONTAIN_ROUTING)" \
		--holdfix-iters "$(RAPIDWRIGHT_HOLDFIX_ITERS)" \
		--skip-bitstream "$(RAPIDWRIGHT_SKIP_BITSTREAM)" \
		--threads "$(RAPIDWRIGHT_THREADS)" \
		$(foreach c,$(RAPIDWRIGHT_SLOT_CORES),--core "$(c)") \
		$(foreach m,$(RAPIDWRIGHT_SKIP_BB_MODS),--skip-bb "$(m)") \
		$(foreach t,$(RAPIDWRIGHT_EXTRA_TCLS),--extra-tcl "$(abspath $(t))")

uvhs_rapidwright_audit:
	@test -f "$(RAPIDWRIGHT_STITCH_MANIFEST)" && test -f "$(RAPIDWRIGHT_ROUTED_DCP)" || { \
		echo "ERROR: set RAPIDWRIGHT_STITCH_MANIFEST and RAPIDWRIGHT_ROUTED_DCP" >&2; exit 2; \
	}
	$(call rapidwright_java,PostRouteAudit) \
		--manifest "$(RAPIDWRIGHT_STITCH_MANIFEST)" \
		--routed-dcp "$(RAPIDWRIGHT_ROUTED_DCP)" \
		$(if $(strip $(RAPIDWRIGHT_ROUTED_EDF)),--routed-edf "$(RAPIDWRIGHT_ROUTED_EDF)",) \
		$(if $(strip $(RAPIDWRIGHT_PROBED_NETS)),--probed-nets "$(RAPIDWRIGHT_PROBED_NETS)",) \
		--allow-unprobed-deltas "$(RAPIDWRIGHT_ALLOW_UNPROBED_DELTAS)"

uvhs_rapidwright_signoff:
	@test -d "$(RAPIDWRIGHT_SIGNOFF_PROJECT_DIR)/hw.dat" && test -n "$(RAPIDWRIGHT_SIGNOFF_WORK_DIR)" \
		&& test -n "$(strip $(RAPIDWRIGHT_SIGNOFF_SLOTS))" || { \
		echo "ERROR: set RAPIDWRIGHT_SIGNOFF_PROJECT_DIR, RAPIDWRIGHT_SIGNOFF_WORK_DIR, and RAPIDWRIGHT_SIGNOFF_SLOTS" >&2; exit 2; \
	}
	RAPIDWRIGHT_VIVADO="$(RAPIDWRIGHT_VIVADO)" bash "$(RAPIDWRIGHT_DIR)/scripts/run_signoff.sh" \
		--project-dir "$(abspath $(RAPIDWRIGHT_SIGNOFF_PROJECT_DIR))" \
		--work-dir "$(abspath $(RAPIDWRIGHT_SIGNOFF_WORK_DIR))" \
		--strategy "$(RAPIDWRIGHT_SIGNOFF_STRATEGY)" \
		--platform "$(RAPIDWRIGHT_SIGNOFF_PLATFORM)" \
		--threads "$(RAPIDWRIGHT_THREADS)" \
		$(if $(filter 1,$(RAPIDWRIGHT_SIGNOFF_PARALLEL)),--parallel,) \
		$(foreach s,$(RAPIDWRIGHT_SIGNOFF_SLOTS),--slot "$(s)")
