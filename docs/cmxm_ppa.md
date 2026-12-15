# CMXM V1 综合、时序与功耗

**400 MHz 下，兼顾面积和功耗可优先考虑 `d1750`，追求时序裕量可选 `d1500`。** 相比 `d1500`，`d1750` 的单元面积小 3.11%，GEMM 和 GEMV 窗口平均功耗分别低 3.05% 和 4.82%，建立裕量从 +199.411 ps 降至 +144.461 ps。`d1500` 在本轮扫描中最高通过 434.59 MHz，余量仅 +0.412 ps。以下为单一典型角的布线前估算，不能据此承诺芯片工作频率。

P4 沿用 [P3 功能验证](cmxm_verification.md)的六份 RTL，文件摘要未变。顶层 `cmxm_top` 含 8×8 INT8 阵列、控制器及四个 FIFO，不计入测试台、协议断言、外部 CMEM 或片外接口电路。

Nangate45 提供逻辑门、触发器等基础单元及其面积、时序和功耗模型，便于在相同条件下比较不同综合方案。[OpenROAD 所用版本说明](https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/4106cd30ffc33f2bd89ecbbbb95437864e625f5d/flow/platforms/nangate45/README.md)中“不可制造”的限制针对这套通用单元库。**CMXM 的 RTL 仍可用于目标工艺。** 若要流片，需换用目标晶圆厂的工艺库，重新综合、布局布线并完成时序签核。本文数据来自模型估算，不能当作硅片实测结果或实际芯片的性能保证。

## 1. 准备库与功能模型

在项目根目录用同一个 Bash 会话依次执行。需 GNU Make、`curl`、`sha256sum`、已激活的 Python 3.11 虚拟环境，以及可用的 `lc_shell`、`dc_shell`、`pt_shell`、`vcs` 和对应许可证。本轮使用 Library Compiler S-2021.06-SP5、Design Compiler V-2023.12-SP3、PrimeTime V-2023.12 和 VCS V-2023.12-SP2。下例从 OpenROAD-flow-scripts 的固定版本下载[典型角 Liberty](https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/4106cd30ffc33f2bd89ecbbbb95437864e625f5d/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib)，校验后编译为 `.db`。

```bash
set -euo pipefail
mkdir -p sim_build
libdir=$(mktemp -d "$PWD/sim_build/nangate45.XXXXXXXX")
lib=NangateOpenCellLibrary_typical.lib
db="$libdir/nangate.db"
models="$libdir/cells.v"
(
  cd "$libdir"
  curl -fsSL "https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/4106cd30ffc33f2bd89ecbbbb95437864e625f5d/flow/platforms/nangate45/lib/$lib" -o "$lib"
  echo "8d540a4d4cf6d09d27c87ad067857a9c0c2eeb023ab7a56e058cd3113db4e9b1  $lib" | sha256sum -c -
  cat > lc.tcl <<'TCL'
read_lib NangateOpenCellLibrary_typical.lib
write_lib NangateOpenCellLibrary -format db -output nangate.db
if {![file exists nangate.db] || [file size nangate.db] < 10000} {exit 11}
puts "CMXM_DB_READY"
exit
TCL
  lc_shell -f lc.tcl > lc.log 2>&1
  grep -qx CMXM_DB_READY lc.log
  if grep -Ei '^[[:space:]]*(Error|Fatal):' lc.log; then exit 1; fi
)
python -m pip install -r formal/requirements.txt
python scripts/nangate45_models.py "$libdir/$lib" "$models"
```

[模型生成脚本](../scripts/nangate45_models.py)用 `pyosys==0.71` 转换 127 个有逻辑输出的单元，校验源文件和模型的 SHA-256，拒绝覆盖已有文件。模型不带延迟和时序检查。可在另一台机器上生成模型后将其与同源的 `.db` 一起用于分析。

## 2. 综合与同网表扫频

以 `d1500` 为例，DC 目标周期设为 1.5 ns，PT 在同一网表上检查默认周期、约 425 MHz 和两个边界点。省略 `PERIOD_NS` 时 DC 默认 4 ns。复跑 `d1750` 时改用 `PERIOD_NS=1.75`，并将 `PERIODS_NS` 中的 2.301、2.300 换为 2.356、2.355。

```bash
make synth TARGET_DB="$db" PERIOD_NS=1.5 | tee "$libdir/synth.log"
synth=$(sed -n 's/^CMXM_SYNTH_DIR=//p' "$libdir/synth.log")
netlist="$synth/cmxm_top.v"
test -s "$netlist"
make sta TARGET_DB="$db" NETLIST="$netlist" \
  PERIODS_NS='4 3 2.5 2.352941 2.301 2.300 2 1.75 1.5 1.25 1 0.8 0.6' | tee "$libdir/sta.log"
sta=$(sed -n 's/^CMXM_STA_DIR=//p' "$libdir/sta.log")
cat "$sta/sweep.csv"
```

[DC](../scripts/cmxm_dc.tcl) 对各目标均执行 `compile -map_effort high`，保留层次，不主动插入门控时钟。`rtl.f` 记录输入，`cmxm_top.v` 和 `cmxm_top.sdc` 为综合输出。`mapping.rpt` 按完整名称单列两个内建常量引用 `**logic_0**` 和 `**logic_1**`。各网表均只有一个时钟，无未映射单元、其他黑盒或锁存器。

- **面积**取 `area.rpt` 中的 `Total cell area`，以 Nangate45 标准单元面积之和计，按 µm² 读取。层级子项已包含在父项中。线负载模型未提供互连面积，不能使用未定义的 `Total area`。未计入布线、布局留白、时钟树或封装面积。
- **时序**由 [PT](../scripts/cmxm_sta.tcl) 对同一网表逐点更新[共享约束](../scripts/cmxm_constraints.tcl)，不叠加原 SDC。改变 DC 目标会改变逻辑映射。目标越紧，最终通过频率未必越高。
- **判断**以 `sweep.csv` 中的实际裕量为准。频率为 `1000 / 周期(ns)` MHz。最差 setup 或 hold 裕量小于 0 时标为 `VIOLATED`，工具可正常退出。`MET` 仅表示两项裕量非负，首点的 `check_timing.rpt`、`disabled.rpt` 和 `analysis_coverage.rpt` 用于排查遗漏约束、禁用时序弧及未测试的检查项。各点按顺序存入 `p01/` 等目录，含最多各 10 条 setup 和 hold 路径及 `violations.rpt`。最高通过频点受采样间隔和当前映射限制。

典型角为 1.10 V、25 °C，库单位 1 ns、1 fF。单一理想时钟 `clk`，setup 不确定度 0.05 ns，hold 为 0。除 `clk` 和异步 `rst_n` 外，710 位输入与全部 317 位输出的最小延迟为 0，最大延迟为当点周期的 15%。输入转换时间 0.05 ns，每位输出负载 5 fF。`rst_n` 设为假路径，不检查恢复和移除。沿用库默认线负载 `5K_hvratio_1_1`，无提取寄生参数、多角或时钟树分析。

### 扫描结果

八张网表共执行 315 次 PT 周期检查，去重后有 284 个网表与周期组合。下表的目标 setup 是 PT 在 DC 目标周期上测得的最差建立裕量。边界列依次为最短通过周期和再缩短 1 ps 后的首个失败周期。最后一列固定在 2.5 ns，便于比较不同网表。

| 网表 | DC 目标 ns | 单元面积 µm² | 目标 setup ps | 通过 / 失败 ns | 最高通过 MHz | 400 MHz setup / hold ps |
|---|---:|---:|---:|---:|---:|---:|
| d4000 | 4.00 | 114740.43 | +2.559 | 3.998 / 3.997 | 250.13 | -1497.441 / +64.730 |
| d3000 | 3.00 | 120650.42 | -548.733 | 3.549 / 3.548 | 281.77 | -1048.733 / +64.730 |
| d2500 | 2.50 | 123598.50 | 0.000 | 2.500 / 2.499 | 400.00 | 0.000 / +56.442 |
| d2000 | 2.00 | 123393.15 | -499.488 | 2.500 / 2.499 | 400.00 | +0.512 / +59.149 |
| d1750 | 1.75 | 125375.64 | -605.539 | 2.356 / 2.355 | 424.45 | +144.461 / +59.149 |
| d1500 | 1.50 | 129393.57 | -800.589 | 2.301 / 2.300 | 434.59 | +199.411 / +58.234 |
| d1250 | 1.25 | 132137.90 | -1064.238 | 2.315 / 2.314 | 431.97 | +185.762 / +59.149 |
| d1000 | 1.00 | 129056.55 | -1323.698 | 2.324 / 2.323 | 430.29 | +176.302 / +58.312 |

400 MHz 时，`d2000` 的 setup 仅 +0.512 ps，`d2500` 在报告精度下为零。2.352941 ns（约 425 MHz）时，`d1500` 仍有 +52.352 ps，`d1750` 已降至 -2.598 ps。频率按通过周期换算并四舍五入，实际约束请使用周期原值。个位皮秒及更小的裕量仅反映工具读数，不能视为布线后余量。

**500 MHz 时八张网表均失败。** 最好的 `d1500` 仍为 -0.300589 ns，共有 1673 个建立违例端点。其中 1414 个分布在全部 64 个 PE 的累加寄存器上，另有 259 个位于 GEMV 的 `s1_sum`。相比之下，2.300 ns 时仅有 3 个 PE 的 6 个端点违例。若以 500 MHz 为目标，应同时检查这两类逻辑，仅修复最差路径远远不够。

### `d1500` 的关键路径

在 2.301 ns，最长路径从 B FIFO 的 `u_b_buf/rd_ptr_reg_0_/CK` 到第 0 行第 0 列 PE 的 `acc_out_reg_29_/SE`。按 `timing_max.rpt` 首条路径的增量分组，B FIFO 约 375 ps，顶层逻辑 115 ps，PE 周边逻辑 160 ps，乘法器 1135 ps，累加器 388 ps。数据到达时间为 2.173093 ns，扣除 0.050000 ns 时钟不确定度和 0.077495 ns 建立时间，剩余 +0.412 ps。2.300 ns 时为 -0.589 ps。

该端点的 `SDFFR_X2` 将 `D` 接 1、`SI` 接 0，复位释放后下一状态为 `SE ? SI : D`，即 `~SE`。`SE` 承载实际数据，时序分析和等价检查均保留这条路径。针对 `PTE-003`，各批 `disabled.rpt` 中仅有常量传播 `p` 和条件弧 `C`，未见断环标志 `l` 或 `L`。唯一未设输入延迟的端口是 `rst_n`。

### 边界复核与未检查项

另为每张网表独立重新读入一次，在最短通过周期复查。16 条最差 setup 和 hold 路径的起点、终点与裕量均和扫描一致。逐引脚对照 `omitted.rpt.gz` 与网表后，确认以下范围。

- 每张网表的 8724 个有效数据脚和 317 个输出均检查了 setup 和 hold，时钟 `CK` 的 17448 项最小脉宽检查也均已执行。未测的 setup 和 hold 全部来自 `SDFFR` 的常量 `D`、`SI`，原因为 `constant_disabled`。例如 `d1500` 的 22 个此类单元各有两个常量数据脚，setup 和 hold 各未测 44 项。
- 每张网表的 8724 个异步复位脚 `RN` 均未检查恢复与移除（`no_startpoint_clock`）及最小脉宽（`no_clock`）。少量常高的 `SN` 也未检查这三项（`constant_disabled`），`d1500` 有 1 个。不能据此判断异步复位释放是否安全。

## 3. 门级活动与功耗

DC 的 `power.rpt` 使用默认活动假设。下表采用 VCS 零延迟门级仿真的开关活动，由 PrimeTime PX 计算窗口平均功耗。仅选用同一网表已通过时序检查的周期。下例运行 400 MHz，`PERIOD_PS` 以 ps 表示，须为正偶数。复跑 250 MHz 时设为 4000。

```bash
ps=2500
awk -F, -v ps="$ps" '
  NR > 1 && $2*1000 == ps {n++; if ($6 != "MET") bad=1}
  END {exit (!n || bad)}
' "$sta/sweep.csv" &&
  make power TARGET_DB="$db" NETLIST="$netlist" CELL_MODELS="$models" PERIOD_PS="$ps"
```

`CMXM_POWER_DIR` 下每个场景独立复位并记录 `activity.vcd`。前 4 拍复位，再等待 1 拍。窗口从第 5 个完整周期后开始，连续覆盖提交、预取、计算、排空及最终完成通知。以下为[测试台](../tb/cmxm_power_tb.sv)核对的预期计数，区别于[单任务接口延迟](cmxm_performance.md)。

| 场景 | 任务数 | 每任务 M×N×K | 窗口拍数 | A / B 读次数 | 输出拍数 | 有效 MAC |
|---|---:|---|---:|---:|---:|---:|
| idle | 0 | 空闲，时钟运行 | 512 | 0 / 0 | 0 | 0 |
| gemm | 4 | 8×8×128 | 616 | 512 / 64 | 32 | 32768 |
| gemv | 32 | 1×8×128 | 708 | 512 / 512 | 32 | 32768 |

种子固定为 `0xc0de2301`，输入为非零 INT8。两路读请求始终授权，下一拍返回数据，下游始终就绪。每个场景检查输出数据、顺序、地址及任务完成。[功耗脚本](../scripts/cmxm_power.sh)逐场景启动 PX，用 `read_vcd -strip_path cmxm_power_tb/dut` 读入 DUT 活动。`annotation.rpt` 中 `Nets` 行的活动文件来源数须等于网络总数，只看四舍五入后的比例可能漏掉未标注网络。先核对 `sim.log`、`clock.rpt`、`units.rpt`、`annotation.rpt` 和 `pt.log`，再从各场景 `power.rpt` 读取内部、开关、漏电与总功耗，分层结果见 `power_hier.rpt`。

### 实测活动下的功耗与能效

下表取 PX 场景报告的 `Total Power`，从 W 换算为 mW。6 个工作点的 18 个场景均通过检查，活动标注覆盖全部网络。`d4000` 首次运行因日志检查误报而提前结束，修正后完整重跑，仅计入重跑结果。以 `d1500` 为例，87090 条网络均从同网表的 VCD 获取活动。400 MHz 空闲时，时钟组占总功耗的 90.52%，其中包含寄存器时钟引脚的内部功耗（标记 `i`）。

| 网表 | MHz | 空闲 mW | GEMM mW | GEMM pJ/MAC | GEMV mW | GEMV pJ/MAC |
|---|---:|---:|---:|---:|---:|---:|
| d4000 | 250 | 17.798 | 29.818 | 2.242 | 29.898 | 2.584 |
| d2000 | 250 | 18.035 | 33.298 | 2.504 | 32.194 | 2.782 |
| d2000 | 400 | 27.416 | 51.784 | 2.434 | 50.015 | 2.702 |
| d1750 | 400 | 27.500 | 52.975 | 2.490 | 50.537 | 2.730 |
| d1500 | 250 | 18.255 | 35.155 | 2.644 | 34.195 | 2.955 |
| d1500 | 400 | 27.637 | 54.642 | 2.568 | 53.099 | 2.868 |

一次有效乘加计 1 MAC。窗口时长为拍数乘以周期。总能耗为平均总功耗（mW）乘以窗口时长（ns），单位 pJ，含漏电且不扣空闲功耗。计算场景除以有效 MAC 数得到 pJ/MAC。有效 MAC 数除以窗口时长（ns）得到 GMAC/s。

- **吞吐量**随频率变化。250 MHz 下 GEMM 和 GEMV 分别为 13.299 和 11.571 GMAC/s，400 MHz 下为 21.278 和 18.513 GMAC/s。两类窗口分别达到每拍 64 MAC 峰值的 83.12% 和 72.32%。
- **同一网表提频**会缩短窗口。以 `d1500` 的 GEMM 为例，1.10 V 下从 250 提至 400 MHz，窗口由 2464 ns 缩至 1540 ns，总能耗由 86.623 nJ 降到 84.149 nJ。动态能耗均约 2.442 pJ/MAC，漏电功率均约 2.677 mW，漏电能耗由 0.201 降至 0.126 pJ/MAC。
- **同频比较**时，250 MHz 已测方案中 `d4000` 的面积和三场景功耗最低，但 setup 只有 +2.559 ps。若优先考虑余量，`d2000` 在该频点为 +1.500512 ns，代价是面积和功耗增加。

零延迟活动无法反映真实延迟毛刺，固定输入分布和无反压条件不能代表任意负载。库编译警告 `LBDB-272` 涉及负的单元传播延迟表项，`LBDB-366` 指出库未指定内部功耗核算方式，`LBDB-607` 指出部分引脚缺少内部功耗组。完整活动标注不能消除这些模型限制。

## 4. 结果复核与边界

- **面积复核**在本地用 Yosys 展平 DC 网表，逐类核对单元数量。各网表按 Liberty 的 `area` 和同版本 [LEF](https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/4106cd30ffc33f2bd89ecbbbb95437864e625f5d/flow/platforms/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef) 的 `SIZE` 宽乘高求和，结果相等，与 DC 相差均小于 0.002 µm²。库中面积不一致的 `FILLCELL_X2` 未被使用。LEF 的 SHA-256 为 `a43aea339f12a57a63497783e508ba16f3da2dc056d3247dec7d99707c2dedef`。
- **门级回归**在本地 Verilator 上覆盖各网表。每份网表均通过 12 项功能测试，26 条基准数据逐字节匹配 RTL。VCS 独立复跑 `d4000` 和 `d1500`，两份网表的 XML 均记录 12 项功能测试和 1 项基准测试通过，26 条基准数据均与 RTL 逐字节一致。两次编译各记录 4 条 `VPI-CT-NS` 警告和 2 条 GPI `ERROR`，涉及编译器不支持的 VPI 调用及仿真开始、结束回调注册失败。
- **二态等价检查**将 RTL 经 Yosys 处理、送入 ABC 前的逻辑与各 DC 网表分块比较。每侧 64 路有符号乘法分别穷举 65536 对输入。其余逻辑以乘积为共享自由输入，由 ABC 比较乘数、端口输出、时钟和复位控制、对应状态的下一拍值，保留 `SE` 的数据选择功能。8316 位参考状态对应 8488 个 DC 寄存器，另外 236 位作为独立自由输入。结论以共同复位、当前对应状态一致为前提，不覆盖任意上电状态、四态传播或 SDF 延迟仿真。

P4 原始证据包 `cmxm-p4-evidence.zip` 的 `data/` 目录中，`area.csv`、`sweep.csv`、`limits.csv` 对应面积与时序，`setup_endpoints.csv` 统计建立违例端点。`critical_paths.csv` 对应 DC 目标周期，`critical_paths_at_limit.csv`、`rechecks.csv` 和 `omitted_checks.csv` 对应独立边界复核。`power.csv`、`activity.csv`、`workload_metrics.csv` 给出功耗、活动和能效。按包根 `GUIDE.md` 可查原始报告、逐拍核对端口波形并重放分块证明。
