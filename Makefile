SIM ?= verilator
TOPLEVEL_LANG ?= verilog
COV ?= $(if $(filter cov_report,$(MAKECMDGOALS)),1,0)
WAVES ?= 0
ifneq ($(filter assertions,$(MAKECMDGOALS)),)
override SVA = 1
endif
SIM_BUILD ?= sim_build/$(SIM)-cov$(COV)-waves$(WAVES)$(if $(filter 1,$(SVA)),-sva)
COCOTB_RESULTS_FILE ?= $(SVA_DIR)results.xml

VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_pkg.sv
VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_fifo.sv
VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_pe.sv
VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_array.sv
VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_ctrl.sv
VERILOG_SOURCES += $(CURDIR)/rtl/cmxm_top.sv

TOPLEVEL = cmxm_top
MODULE = test_cmxm,test_cmxm_extra
export PYTHONPATH := $(CURDIR)/tb:$(PYTHONPATH)
export PYTHONIOENCODING := utf-8

ifeq ($(SIM),verilator)
COMPILE_ARGS += -Wall
ifeq ($(SVA),1)
COMPILE_ARGS += --assert
endif
ifeq ($(COV),1)
COMPILE_ARGS += --coverage
SIM_ARGS += +verilator+coverage+file+$(SIM_BUILD)/coverage.dat
endif
ifeq ($(WAVES),1)
COMPILE_ARGS += --trace-fst --trace-structs
SIM_ARGS += --trace
endif
COVERAGE_CMD = verilator_coverage --annotate cov_annotated $(SIM_BUILD)/coverage.dat
else ifeq ($(SIM),vcs)
COCOTB_VENV ?= $(HOME)/venvs/cocotb-vcs
ifeq ($(COV),1)
# VCS 在 SIM_BUILD 中编译，编译和运行都需要 -cm。
EXTRA_ARGS += -cm line+cond+fsm+tgl+branch
COMPILE_ARGS += -cm_dir simv.vdb
endif
COVERAGE_CMD = urg -dir $(SIM_BUILD)/simv.vdb -report urg_report
else
$(error 不支持的 SIM=$(SIM)，请用 SIM=verilator 或 SIM=vcs)
endif

# 让 cocotb-config、仿真器内嵌的 Python 和 XML 检查使用同一环境。
ifneq ($(COCOTB_VENV),)
export PATH := $(abspath $(COCOTB_VENV))/bin:$(PATH)
endif
export SIM SIM_BUILD VERILOG_SOURCES TOPLEVEL_LANG COMPILE_ARGS SIM_ARGS EXTRA_ARGS
export CUSTOM_COMPILE_DEPS := $(CURDIR)/Makefile
export TOPLEVEL MODULE TESTCASE COCOTB_RESULTS_FILE
# 同时支持 cocotb 1.9 和 2.x。
export COCOTB_TOPLEVEL = $(TOPLEVEL)
export COCOTB_TEST_MODULES = $(MODULE)
export COCOTB_TESTCASE = $(TESTCASE)

ifeq ($(SVA),1)
SVA_DIR = $(SIM_BUILD)/
SVA_LOG = $(SVA_DIR)$(basename $(notdir $(COCOTB_RESULTS_FILE))).log
export CMXM_BENCH_CSV ?= $(SVA_DIR)benchmark.csv
# 只对仿真追加 bind 文件，SpyGlass 仍读取纯 RTL。
regression benchmark: VERILOG_SOURCES += $(CURDIR)/tb/cmxm_protocol_sva.sv
CHECK_SVA = awk '/^CMXM_PROTOCOL_SVA_ACTIVE$$/ { active++ } \
	/CMXM_SVA_|Assertion failed|Fatal:|%Error|^make.*\(ignored\)/ { failed = 1 } \
	END { if (active != 1 || failed) { print "SVA 启动标记异常或仿真失败，请检查", FILENAME; exit 1 } }' "$(SVA_LOG)" &&
endif

COCOTB_MAKE = $(MAKE) --no-print-directory -f "$$(cocotb-config --makefiles)/Makefile.sim"
CHECK = $(CHECK_SVA) python3 tb/check_results.py "$(COCOTB_RESULTS_FILE)" "$(MODULE)" "$(TESTCASE)"

.PHONY: sim assertions regression benchmark check cov_report clean
sim assertions: regression

benchmark: MODULE = test_cmxm_perf
benchmark: COCOTB_RESULTS_FILE = $(SVA_DIR)benchmark.xml
ifeq ($(COV),1)
benchmark: SIM_BUILD := $(SIM_BUILD)-benchmark
endif

# 先清理旧 XML 再启动仿真。cocotb 1.9 可能在用例失败时返回 0。
regression benchmark:
	$(RM) "$(COCOTB_RESULTS_FILE)"
ifeq ($(SVA),1)
	@mkdir -p "$(SIM_BUILD)"
	+@rc=0; $(COCOTB_MAKE) "$(COCOTB_RESULTS_FILE)" > "$(SVA_LOG)" 2>&1 || rc=$$?; \
	if [ "$$rc" -ne 0 ]; then echo "CMXM_SVA_RUN_FAILED rc=$$rc" >> "$(SVA_LOG)"; fi; \
	cat "$(SVA_LOG)"; exit "$$rc"
else
	+$(COCOTB_MAKE) "$(COCOTB_RESULTS_FILE)"
endif
	@$(CHECK)

check:
	@$(CHECK)

cov_report:
	$(COVERAGE_CMD)

clean:
	+$(COCOTB_MAKE) clean

.PHONY: formal
formal:
	python3 formal/run.py $(VERILOG_SOURCES)

.PHONY: spyglass
spyglass: scripts/cmxm_lint.tcl
	@set -e; \
	mkdir -p sim_build; \
	work=$$(mktemp -d sim_build/spyglass.XXXXXXXX); \
	echo "SpyGlass 日志 $$work/sg_run.log"; \
	printf '%s\n' $(VERILOG_SOURCES) > "$$work/cmxm_lint.f"; \
	cp "$<" "$$work/"; \
	cd "$$work"; \
	sg_shell -tcl cmxm_lint.tcl -shell_log_file sg_shell.log > sg_run.log 2>&1; \
	awk '/Reported Messages:/ { print; $$1 = $$1; seen = 1; \
	    if ($$0 !~ /Reported Messages: 0 Fatals?, 0 Errors?, [0-9]+ Warnings?, [0-9]+ Infos?$$/) bad = 1 \
	} END { exit (!seen || bad) }' sg_run.log

.PHONY: synth
synth: export PERIOD_NS ?= 4.0
synth: scripts/cmxm_dc.tcl scripts/cmxm_constraints.tcl
	@set -e; \
	test -f "$$TARGET_DB" && test -s "$$TARGET_DB" || { echo "请指定 TARGET_DB=/path/to/library.db" >&2; exit 1; }; \
	case "$$TARGET_DB" in /*) ;; *) export TARGET_DB="$$PWD/$$TARGET_DB";; esac; \
	mkdir -p sim_build; \
	work=$$(mktemp -d sim_build/synth.XXXXXXXX); \
	echo "CMXM_SYNTH_DIR=$$PWD/$$work"; \
	printf '%s\n' $(VERILOG_SOURCES) > "$$work/rtl.f"; \
	cp $^ "$$work/"; \
	cd "$$work"; \
	dc_shell -f cmxm_dc.tcl > dc.log 2>&1 || { rc=$$?; tail -n 30 dc.log; exit "$$rc"; }; \
	for f in cmxm_top.v cmxm_top.sdc mapping.rpt check_design.rpt check_timing.rpt \
	         area.rpt qor.rpt timing_max.rpt timing_min.rpt violations.rpt power.rpt; do \
	    test -s "$$f" || { echo "缺少有效输出 $$f，请检查 dc.log" >&2; exit 1; }; \
	done; \
	awk '/^[[:space:]]*(Error|ERROR|Fatal|FATAL):/ { print; bad = 1 } \
	    FILENAME == "mapping.rpt" && /^clocks=1 unmapped=0 blackboxes=0 latches=[0-9]+$$/ { print; mapped++ } \
	    FILENAME == "dc.log" && /^CMXM_SYNTH_DONE$$/ { done++ } \
	    END { if (bad || mapped != 1 || done != 1) { print "综合失败，请检查 dc.log 和 mapping.rpt"; exit 1 } }' dc.log *.rpt

.PHONY: sta
sta: export PERIODS_NS ?= 4 3 2.5 2 1.75 1.5 1.25 1 0.8 0.6
sta: scripts/cmxm_sta.tcl scripts/cmxm_constraints.tcl
	@set -e; \
	test -f "$$TARGET_DB" && test -s "$$TARGET_DB" || { echo "请指定 TARGET_DB=/path/to/library.db" >&2; exit 1; }; \
	test -f "$$NETLIST" && test -s "$$NETLIST" || { echo "请指定 NETLIST=/path/to/cmxm_top.v" >&2; exit 1; }; \
	case "$$TARGET_DB" in /*) ;; *) export TARGET_DB="$$PWD/$$TARGET_DB";; esac; \
	case "$$NETLIST" in /*) ;; *) export NETLIST="$$PWD/$$NETLIST";; esac; \
	mkdir -p sim_build; \
	work=$$(mktemp -d sim_build/sta.XXXXXXXX); \
	echo "CMXM_STA_DIR=$$PWD/$$work"; \
	cp $^ "$$work/"; \
	cd "$$work"; \
	pt_shell -f cmxm_sta.tcl > pt.log 2>&1 || { rc=$$?; tail -n 30 pt.log; exit "$$rc"; }; \
	n=0; files="pt.log sweep.csv units.rpt check_timing.rpt analysis_coverage.rpt"; \
	for p in $$PERIODS_NS; do \
	    n=$$((n + 1)); dir=$$(printf 'p%02d' "$$n"); \
	    files="$$files $$dir/timing_max.rpt $$dir/timing_min.rpt $$dir/violations.rpt"; \
	done; \
	for f in $$files; do \
	    test -s "$$f" || { echo "缺少有效输出 $$f，请检查 pt.log" >&2; exit 1; }; \
	done; \
	awk -F, -v n="$$n" '/^[[:space:]]*(Error|ERROR|Fatal|FATAL):/ { print; bad = 1 } \
	    FILENAME == "pt.log" && /^CMXM_STA_DONE$$/ { done++ } \
	    FILENAME == "sweep.csv" { print; if (FNR > 1) { rows++; if (NF != 10 || $$6 !~ /^(MET|VIOLATED)$$/) bad = 1 } } \
	    END { if (bad || done != 1 || !n || rows != n) { print "时序扫描失败，请检查 pt.log 和 sweep.csv"; exit 1 } }' $$files

.PHONY: power
power: export PERIOD_PS ?= 4000
power: scripts/cmxm_power.sh scripts/cmxm_power.tcl scripts/cmxm_constraints.tcl tb/cmxm_power_tb.sv
	@bash $<
