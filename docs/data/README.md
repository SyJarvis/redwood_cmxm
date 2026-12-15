# CMXM V1 性能数据与复算

七张表支持离线复核[性能评估](../cmxm_evaluation.md)。**单任务延迟和连续任务窗口使用不同的起止点**。比较 GEMM 与 GEMV 的单次延迟用 `benchmark.csv`，估算指定网表的吞吐量和能耗用 `power.csv` 与 `workload_metrics.csv`。面积、时序和功耗采用 Nangate45 典型角、布线前模型。

## 从 CSV 复算

在项目根目录运行。只需 Python 3 标准库和本目录中的 CSV，无需仿真器、商业 EDA 工具或历史压缩包。

```bash
python3 -B - <<'PY'
import csv
from decimal import Decimal
from pathlib import Path

def rows(name):
    with (Path("docs/data") / name).open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))

cycles = {r["mode"]: int(r["outLast"]) for r in rows("benchmark.csv")
          if (r["m"], r["n"], r["k"], r["pressure"]) == ("1", "64", "4096", "none")}
print(f"GEMV 加速比 {cycles['0'] / cycles['1']:.2f} 倍")

period = Decimal("2.5")
setup = {r["label"]: Decimal(r["setup_wns_ns"]) * 1000 for r in rows("sweep.csv")
         if Decimal(r["period_ns"]) == period and r["status"] == "MET"}
for r in rows("power.csv"):
    if Decimal(r["period_ns"]) == period and r["workload"] == "gemm":
        ns = period * int(r["cycles"])
        pj = Decimal(r["total_mw"]) * ns / int(r["macs"])
        print(f"{r['label']}  {setup[r['label']]:+.3f} ps  {pj:.3f} pJ/MAC")
PY
```

首行应为 7.94 倍。其余行列出 400 MHz 下有 GEMM 功耗记录的三张网表。`d1750` 得到 +144.461 ps 和 2.490 pJ/MAC，`d1500` 得到 +199.411 ps 和 2.568 pJ/MAC。`d2000` 的能耗较低，为 2.434 pJ/MAC，但建立裕量仅 +0.512 ps。

## 数据字典与连接方法

### 单任务

[benchmark.csv](benchmark.csv) 的 26 行由 `mode, m, n, k, pressure` 唯一确定。`mode` 取 0 表示 GEMM，取 1 表示 GEMV。20 行 `none` 无反压，另 6 行在偶数拍限制 `A`、`B` 或 `out` 中的一路。

- 任务握手为第 0 拍。`req_a1`、`req_b1` 是首次读握手拍号，`out1`、`outLast` 是首末输出握手拍号，`done` 是完成通知拍号，比 `outLast` 晚一拍。
- `a_reads`、`b_reads` 和 `beats` 分别统计两路读握手和输出握手。`stalls` 记录有请求或有效输出却未握手的拍数，部分等待可与其他工作重叠。
- `read_Bpc` 为 `(8 × a_reads + 64 × b_reads) / outLast`，`peak_Bpc` 为两口同拍返回的最大总字节数。`mac_per_cycle` 为 `m × n × k / outLast`，`util_pct` 以每拍 64 次有效乘加为满载。平均带宽、每拍乘加数和利用率各自保留至多 4 位小数。

### 网表与扫频

按 `label` 关联同一网表。`d1750` 表示 Design Compiler 的目标周期 `target_ns` 为 1.75 ns。PrimeTime 对这份网表逐点检查的周期为 `period_ns`，频率 `frequency_mhz = 1000 / period_ns`。连接时按数值比较周期，例如 `4` 与 `4.0` 等价，避免用舍入后的频率匹配。

| 表 | 数据行 | 字段和用途 |
|---|---:|---|
| [area.csv](area.csv) | 8 | `cells` 为叶单元数，`registers` 为其中的寄存器数。`area_um2`、`seq_area_um2`、`comb_area_um2` 分别给出总、时序、组合单元面积（µm²）。`design_violations` 仅统计目标周期下建立和保持之外的约束违例。 |
| [sweep.csv](sweep.csv) | 284 | 每个 `label, period_ns` 一行。`setup_wns_ns` 与 `hold_slack_ns` 为最差建立与保持裕量（ns），两者均非负时 `status` 为 `MET`，否则为 `VIOLATED`。`*_start`、`*_end` 是相应路径的起终点。 |
| [limits.csv](limits.csv) | 8 | `points` 为去重后的测点数。`pass_*` 给出最短通过周期、频率及两项裕量，`fail_*` 对应比它短 1 ps 的相邻失败点。边界只适用于当前采样和模型。 |
| [setup_endpoints.csv](setup_endpoints.csv) | 315 | `stage, run, point` 定位单次扫描报告。`setup_violations` 为建立违例端点总数，`pe_acc_sites` 为累加器出现违例的 PE 数。`pe_acc` 至 `output` 各列按模块统计端点，其和为总数。 |

端点表保留重复扫描。先按 `label, period_ns` 分组，确认组内计数一致后每组取一行。比如 `d1500` 在 2 ns 有两次记录，每次均有 1673 个建立违例端点。报告中标为违例但显示值舍入为 0.00 的端点仍计入。并列最差路径的报告顺序可能不同。

### 功耗与连续任务

下列两表各有 18 行，以 `label, period_ns, workload` 一一对应，按前两列与 `sweep.csv` 关联。六个工作点各含 `idle`、`gemm`、`gemv` 三个场景。`cycles` 是从复位结束并等待一拍后开始的完整窗口拍数，计算场景含任务提交至最终完成通知。`macs` 只计有效乘加。GEMM 的 4 个任务与 GEMV 的 32 个任务各自合计 32768 MAC。

- [power.csv](power.csv) 的 `internal_mw`、`switching_mw`、`leakage_mw`、`total_mw` 为窗口平均内部、开关、漏电和总功耗。`pj_per_mac` 取报告总功耗（mW）乘窗口时长（ns）再除以有效 MAC 数，含漏电，不扣空闲功耗。各分项已分别舍入，合计可能与报告总量略有差异。
- [workload_metrics.csv](workload_metrics.csv) 给出同一工作点的时序裕量。`window_ns = cycles × period_ns`，`window_nj = total_mw × window_ns / 1000`。`mac_per_cycle`、`utilization_pct` 和 `gmac_per_s` 依次为每拍有效 MAC、相对 64 MAC/拍的利用率和 `macs / window_ns`。`dynamic_pj_per_mac` 按内部与开关功耗之和计算，`leakage_pj_per_mac` 和 `total_pj_per_mac` 按漏电和总功耗计算。空闲时每 MAC 能耗字段留空。

## 来源与复跑

数据来自 P4 历史快照 `cmxm-p4-evidence.zip`，SHA-256 为 `be2a138d549a458502b8a01fdd87b2993bac76446f9752a2094c0c6b33b3831d`。`benchmark.csv` 来自包内 `evidence/rtl/benchmark.csv`，仅将 CRLF 换行转成 LF。另六张表逐字节取自包内 `data/` 下的同名文件。所有表均保留原字段、行序与精度。

当前文档已更新。核对实现版本时，请比较六份 RTL 与包内的 `rtl.sha256`。也可在项目根目录直接重算这份清单的 SHA-256，预期值为 `14c7d7f339f377ae9930cbff29897de4beff98cc5a8ab8d0d72dc677060fb454`。

```bash
LC_ALL=C shasum -a 256 rtl/cmxm_*.sv | shasum -a 256
```

要重新测量，按[单任务基准](../cmxm_performance.md)执行 `make benchmark`。综合、扫频与活动功耗的条件和命令见[PPA 说明](../cmxm_ppa.md)。若持有历史包，可按包内 `GUIDE.md` 从原始报告和端口波形复核数据。
