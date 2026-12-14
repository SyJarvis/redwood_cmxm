SIM ?= verilator
TOPLEVEL_LANG ?= verilog

VERILOG_SOURCES += $(PWD)/rtl/cmxm_pkg.sv
VERILOG_SOURCES += $(PWD)/rtl/cmxm_fifo.sv
VERILOG_SOURCES += $(PWD)/rtl/cmxm_pe.sv
VERILOG_SOURCES += $(PWD)/rtl/cmxm_array.sv
VERILOG_SOURCES += $(PWD)/rtl/cmxm_ctrl.sv
VERILOG_SOURCES += $(PWD)/rtl/cmxm_top.sv

TOPLEVEL = cmxm_top
MODULE   = test_cmxm
export PYTHONPATH := $(PWD)/tb:$(PYTHONPATH)

# 开启全告警检查 + FST 波形转储 + Verilator 代码覆盖率统计
EXTRA_ARGS += --trace --trace-fst --trace-structs
EXTRA_ARGS += --coverage
EXTRA_ARGS += -Wall -Wno-DECLFILENAME

include $(shell cocotb-config --makefiles)/Makefile.sim

# 一键导出人类可读的覆盖率报告
cov_report:
	verilator_coverage --annotate cov_annotated logs/coverage.dat || \
	verilator_coverage --annotate cov_annotated coverage.dat