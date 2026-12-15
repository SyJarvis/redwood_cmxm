# Redwood CMXM V1

## 1. 概述与设计范围

CMXM（Core Matrix Multiply Engine）是 Redwood 单个 Tile 内的矩阵计算引擎。V1 复用一套 $8 \times 8$ INT8 乘加阵列，支持 Prefill 阶段的脉动阵列 GEMM 和单 Batch Decode 阶段的并行 GEMV。

- [V1 研究结论与验证记录](docs/cmxm_v1_summary.md)汇总设计取舍与单图核对结果。[ResNet-18 协同计算方案](docs/cmxm_resnet18.md)说明 CPU 与 CMXM 的分工，另有[方案 PDF](output/pdf/cmxm-resnet18.pdf)。
- [评审版 PDF](output/pdf/cmxm-v1-review.pdf) 用 8 页概括架构取舍、400 MHz 候选方案和 500 MHz 的时序瓶颈。
- [架构研究](docs/cmxm_architecture.md)解释两种模式如何复用阵列。接口、描述符和数据布局见[规格书](docs/cmxm_spec.md)。
- [性能评估](docs/cmxm_evaluation.md)分析吞吐量和瓶颈。例如 `M×N×K = 1×64×4096` 且无反压时，从任务握手到末次输出握手，GEMV 用 4146 拍，GEMM 用 32914 拍。计时口径见[单任务基准](docs/cmxm_performance.md)。
- 复核结果可查[验证说明](docs/cmxm_verification.md)与[综合、时序和功耗](docs/cmxm_ppa.md)，也可直接用 Python 标准库[复算 P4 七张数据表中的指标](docs/data/README.md)。[补充测量](docs/data/examples/README.md)记录了 192 组排程对照及两条非整块任务的逐拍信号。

```
redwood_cmxm/
├── Makefile
├── requirements.txt
├── docs/
│   ├── cmxm_v1_summary.md
│   ├── cmxm_resnet18.md
│   ├── cmxm_spec.md
│   ├── cmxm_architecture.md
│   ├── cmxm_verification.md
│   ├── cmxm_performance.md
│   ├── cmxm_evaluation.md
│   ├── cmxm_ppa.md
│   ├── figures/           # 文档插图
│   └── data/              # CSV 数据表及复算示例
├── formal/
│   ├── requirements.txt
│   ├── run.py
│   ├── cmxm_control.sv    # 控制与预取
│   ├── cmxm_tasks.sv      # 任务数量、顺序及完成时序
│   └── cmxm_fifos.sv      # 4 种实际 FIFO 配置
├── output/pdf/
│   ├── cmxm-v1-review.pdf
│   └── cmxm-resnet18.pdf
├── scripts/
│   ├── cmxm_lint.tcl
│   ├── cmxm_constraints.tcl  # 综合、时序与功耗共用约束
│   ├── cmxm_dc.tcl
│   ├── cmxm_sta.tcl
│   ├── cmxm_power.sh
│   ├── cmxm_power.tcl
│   └── nangate45_models.py
├── rtl/
│   ├── cmxm_pkg.sv
│   ├── cmxm_fifo.sv
│   ├── cmxm_pe.sv
│   ├── cmxm_array.sv
│   ├── cmxm_ctrl.sv
│   └── cmxm_top.sv
└── tb/
    ├── cmxm_model.py      # 位精确 Golden Model + 描述符打包 + 512KB CMEM 模型
    ├── cmxm_protocol_sva.sv  # 仿真专用协议断言
    ├── cmxm_power_tb.sv  # 门级功耗场景与数据检查
    ├── test_cmxm.py       # Driver / Monitor / Scoreboard 和 5 个基础用例
    ├── test_cmxm_extra.py # 请求时序、边界、复位、地址和队列饱和等 7 个扩展用例
    ├── test_cmxm_perf.py  # 独立性能测试
    └── check_results.py   # 核对 XML 用例清单和执行结果
```

## 2. 仿真与回归

### 本地 Verilator

需要 GNU Make、C++ 编译器和 Verilator 5.036 及以上版本。本地验证环境为 GNU Make 3.81、Verilator 5.048、Python 3.11、cocotb 2.1.0 和 NumPy 2.4.6。在项目根目录执行以下命令。

```bash
verilator --version
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install -r requirements.txt
make                     # 等同于 make regression
make check               # 仅复查当前 results.xml
```

全量回归每次重新仿真，核对 12 个用例名。XML 缺失、无效、用例遗漏、重复、失败、报错或跳过都会使命令返回非零。修改用例清单时同步更新 `tb/check_results.py`。

```bash
make MODULE=test_cmxm TESTCASE=test_vp01_corner_shapes
make WAVES=1 MODULE=test_cmxm_extra TESTCASE=test_b_request_timing
make COV=1 regression
make cov_report          # Verilator 逐行标注输出至 cov_annotated/
```

定向仿真会覆盖 `results.xml`，单独复查时需传入相同的 `MODULE` 和 `TESTCASE`。默认关闭波形和覆盖率。Verilator 加 `WAVES=1` 生成 `dump.fst`，建议只对短用例开启。

### 协议断言

`make assertions` 等同于 `make SVA=1 regression`，将 39 条 SystemVerilog 断言绑定到 `cmxm_top`。默认回归不加载检查器。

```bash
make assertions
make SVA=1 check         # 复查断言日志和功能 XML
make SVA=1 benchmark
make COV=1 assertions
make COV=1 SVA=1 cov_report
```

启用 SVA 后，功能日志和 XML 默认保存在 `sim_build/verilator-cov0-waves0-sva/` 下的 `results.log` 和 `results.xml`。检查要求日志中恰有一次 `CMXM_PROTOCOL_SVA_ACTIVE` 且无断言失败。性能测试另存 `benchmark.log`、`benchmark.xml` 和 `benchmark.csv`。

### EDA 服务器 VCS

服务器使用 VCS 和 URG V-2023.12-SP2，需可用的许可证与工具路径。默认使用 `~/venvs/cocotb-vcs` 中的 Python 3.11、cocotb 1.9.2 和 NumPy 2.2.6。已有环境无需安装本地依赖，两种后端均可通过 `COCOTB_VENV=/path/to/venv` 指定环境。

```bash
make SIM=vcs
make SIM=vcs COV=1 regression
make SIM=vcs cov_report  # URG 报告输出至 urg_report/
make SIM=vcs assertions
make SIM=vcs SVA=1 check
make SIM=vcs SVA=1 benchmark
make SIM=vcs COV=1 assertions
make SIM=vcs COV=1 SVA=1 cov_report
```

编译目录按仿真器、覆盖率、波形和断言开关隔离。例如 VCS 同时开启覆盖率和断言时，覆盖库为 `sim_build/vcs-cov1-waves0-sva/simv.vdb`。复查和生成报告时沿用相同开关。不同配置共用报告输出目录，请先保留需要的报告。Verilator 为二态仿真，涉及 X 态的检查需要 VCS 四态复核。

### 形式验证

在已激活的 Python 环境安装 `pyosys==0.71`，已在 macOS arm64 和 Python 3.11 上验证。

```bash
python -m pip install -r formal/requirements.txt
make formal
```

六组检查依次执行 2 步有界检查、时序归纳和可达性求解。每次运行在 `sim_build/formal/run.*/` 下保存证明日志、见证日志和 VCD 波形。控制、任务与 FIFO 的假设和证明范围见[验证说明](docs/cmxm_verification.md)。

### SpyGlass 静态检查

在已配置 `sg_shell`、`SPYGLASS_HOME` 和许可证的 EDA 环境中运行 `make spyglass`，无需激活 cocotb。目标使用与仿真相同的 RTL 清单执行 `lint/lint_rtl`。每次新建 `sim_build/spyglass.XXXXXXXX/`，保留工程、`cmxm_lint.f`、`sg_run.log` 和 `sg_shell.log`。工具执行失败、缺少有效摘要或出现 Fatal、Error 时命令返回非零，请按终端提示查看日志。

### 性能测试

```bash
make benchmark
CMXM_BENCH_CSV=benchmark-vcs.csv make SIM=vcs benchmark
```

性能测试只运行 `test_performance`，保留功能回归结果。关闭 SVA 时，`benchmark.xml` 和 `benchmark.csv` 默认写入项目根目录。可用环境变量 `CMXM_BENCH_CSV` 指定 CSV 路径。`COV=1` 时性能测试使用带 `-benchmark` 后缀的编译目录，`cov_report` 继续读取功能仿真数据。计数口径见[性能测试说明](docs/cmxm_performance.md)。

## 3. 综合、时序与功耗

[Nangate45 典型角结果与复现步骤](docs/cmxm_ppa.md)对比了同一份 RTL 在八个综合目标下的表现。布线前估算中，400 MHz 可优先考虑 `d1750`，建立裕量 +144.461 ps，GEMM 窗口平均功耗 52.975 mW，折合 2.490 pJ/MAC。若优先考虑时序裕量，`d1500` 在 400 MHz 下有 +199.411 ps，最高通过 434.59 MHz 时仅剩 +0.412 ps。

按说明准备目标库和单元模型，用 `make synth` 综合，`make sta` 对同一网表扫频，`make power` 运行 VCS 门级仿真和 PrimeTime PX 分析。结果保存在 `sim_build/` 下的独立目录。参考库仅供研究与流程验证。
