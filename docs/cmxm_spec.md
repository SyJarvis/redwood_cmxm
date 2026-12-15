# Redwood CMXM V1 迷你架构规格书

> **文档编号：** SPEC-CMXM-001  
> **顶层模块：** `cmxm_top`  
> **版本号：** V1.0（基线冻结）  
> **实现与验证栈**　SystemVerilog、Verilator / VCS、cocotb、SVA、Pyosys

---

## 1. 概述与设计范围

**CMXM（Core Matrix Multiply Engine）** 是 Redwood 单个 Tile 内的核心张量计算引擎（Tensor Engine）。本规格书定义 V1 版本的净室复现基线：对齐 Redwood Nano 单 Tile 64 个 INT8 MAC 的核心算力配比，通过一套可复用的 $8 \times 8$ INT8 乘加阵列，同时支持 **Systolic GEMM**（Prefill 阶段）与 **高利用率并行 GEMV**（单 Batch Decode 阶段）。

| 规格项 | V1 设定值 | 设计说明 |
| :--- | :--- | :--- |
| **顶层模块名** | `cmxm_top` | 同步单时钟域设计，所有接口在 `clk` 上升沿采样 |
| **物理阵列规模** | $8 \times 8$（64 个 INT8 MAC） | 固定参数 `ARRAY_M = 8`, `ARRAY_N = 8` |
| **输入精度** | 有符号 `INT8`（补码，$-128 \sim +127$） | 单次乘积内部位宽为有符号 16-bit |
| **累加与输出精度** | 有符号 `INT32`（补码） | V1 采用 32 位补码回绕加法，不做饱和处理。合法描述符下的点积及部分和均不会溢出，见第 7 节 VP-02 |
| **支持运算模式** | `mode=0`：GEMM；`mode=1`：GEMV | 共享同一套 64 个乘法器与 $B$ 矩阵存储排布 |
| **片上存储寻址空间** | 512 KB（`ADDR_W = 19`） | 对齐 Redwood 单 Tile 本地 CMEM 容量 |
| **维度支持范围** | $M, N, K \in [1, 65535]$ | 支持任意非 8 倍数尺寸，硬件自动切块与尾部屏蔽 |
| **V1 显式裁剪项** | 无激活/量化后处理、无影子寄存器重叠 | 后处理归属下游 CVXM；Tile 间波前重叠留作 V2 优化 |

---

## 2. 顶层接口信号定义

各接口在 `clk` 上升沿采样。`rst_n` 为低电平有效异步复位，集成方须保证同步释放。下表方向均以 `cmxm_top` 模块自身为视角。

### 2.1 时钟、复位与状态信号

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `clk` | Input | 1 | 系统主时钟 |
| `rst_n` | Input | 1 | 低电平有效复位 |
| `busy` | Output | 1 | 存在已接收且末拍尚未交付的任务时为高，包括仍在输出 FIFO 等待的任务 |
| `task_done` | Output | 1 | 当且仅当前一拍有任务末拍握手时为高，允许连续多拍为高 |
| `task_done_id` | Output | 4 | 与 `task_done` 同拍有效，标识刚完成的任务 ID |

复位清空队列，取消当前任务、在途读和未发出的完成通知。CMEM 同步丢弃旧请求，释放复位的首个采样沿没有旧响应或完成通知，可以接收新任务。

### 2.2 任务控制接口（来自 CTM / SE）

在 `task_valid && task_ready` 的上升沿接收任务。任务按接收顺序交付，允许重复使用同一 ID。最多可有 7 条任务尚未交付末拍，分别占用任务 FIFO 的 2 个槽、控制器的 1 个活动位置，以及输出 FIFO 的 4 个槽（每条任务仅剩 1 拍时）。

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `task_valid` | Input | 1 | 上游任务描述符有效 |
| `task_ready` | Output | 1 | CMXM 任务 FIFO 非满，可接收新任务 |
| `task_desc` | Input | 128 | 打包后的任务描述符（具体位域定义见第 3 节） |

### 2.3 本地存储 CMEM 读接口

CMXM 仅读取本地 CMEM，不写回 CMEM（计算结果直接流式输出至下游 CVXM 向量引擎）。

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `cmem_a_req` | Output | 1 | $A$ 矩阵读请求有效 |
| `cmem_a_gnt` | Input | 1 | CMEM 接受 $A$ 读请求（拉低用于模拟 SRAM Bank 冲突反压） |
| `cmem_a_addr` | Output | 19 | $A$ 读字节地址，强制 **8 字节对齐**（`addr[2:0] == 3'b000`） |
| `cmem_a_rvalid` | Input | 1 | $A$ 读数据有效（`req && gnt` 后固定延迟 1 拍返回） |
| `cmem_a_rdata` | Input | 64 | $A$ 读数据（8 个有符号 INT8，小端排布） |
| `cmem_b_req` | Output | 1 | $B$ 矩阵读请求有效 |
| `cmem_b_gnt` | Input | 1 | CMEM 接受 $B$ 读请求（拉低用于模拟 SRAM Bank 冲突反压） |
| `cmem_b_addr` | Output | 19 | $B$ 读字节地址，强制 **64 字节对齐**（`addr[5:0] == 6'b000000`） |
| `cmem_b_rvalid` | Input | 1 | $B$ 读数据有效（`req && gnt` 后固定延迟 1 拍返回） |
| `cmem_b_rdata` | Input | 512 | $B$ 读数据（64 个有符号 INT8，对应 $8 \times 8$ 权重子块） |

**B 端口峰值读带宽为 64 B/拍。** 两种模式下，每个计算 Tile 均需读取 $\lceil K/8 \rceil$ 个 64 B 块。每拍至多接受一个块地址，`cmem_b_req && cmem_b_gnt` 握手后数据在下一拍返回。同一 Tile 内相邻请求的字节地址递增 64。

* **GEMV** 每个有效输入拍消耗一整块，即 64 B。
* **GEMM** 每个有效输入拍选取块内一行。完整块分 8 个有效输入拍消费，尾块只消费剩余行，停顿时行号保持。按有效输入拍折算，B 端口平均读取 $64\lceil K/8\rceil/K$ B，$K$ 为 8 的倍数时为 8 B。预取 FIFO 与在途读合计可容纳 4 块，读请求间隔由可用槽位与授权决定。例如 $K=32$、缓冲为空且无反压时，可连续 4 拍握手。

### 2.4 流式结果输出接口（去往 CVXM）

采用类 AXI-Stream 协议，每拍输出 8 个 INT32 结果（256-bit）。

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `out_valid` | Output | 1 | 输出数据有效 |
| `out_ready` | Input | 1 | 下游 CVXM 就绪。拉低时暂停交付，输出 FIFO 满后冻结阵列 |
| `out_data` | Output | 256 | 8 个有符号 INT32 结果；通道 $j \in [0,7]$ 位于 `out_data[32*j +: 32]` |
| `out_lane_mask` | Output | 8 | 通道有效掩码；第 $j$ 位为 1 表示有效，为 0 表示 $N$ 维尾部填充（对应数据须驱动为 `32'd0`） |
| `out_last` | Output | 1 | 当前任务的最后一拍有效输出 |
| `out_task_id` | Output | 4 | 当前输出拍所属的任务 ID |

---

## 3. 任务描述符格式（128-bit `task_desc`）

| 位域 | 字段名 | 位宽 | 说明与合法性约束 |
| :--- | :--- | :--- | :--- |
| `[3:0]` | `task_id` | 4 | 任务编号，原样透传至 `out_task_id` 与 `task_done_id` |
| `[4]` | `mode` | 1 | `1'b0` = GEMM 模式；`1'b1` = GEMV 模式 |
| `[7:5]` | `reserved_0` | 3 | 保留位，软件置 0，硬件忽略 |
| `[23:8]` | `m_dim` | 16 | 矩阵 $A$ 与 $D$ 的行数 $M$；`mode=0` 时须满足 $M \ge 1$；`mode=1` 时硬件强制按 $M_{\text{eff}} = 1$ 执行 |
| `[39:24]` | `n_dim` | 16 | 矩阵 $B$ 与 $D$ 的列数 $N$，须满足 $N \ge 1$ |
| `[55:40]` | `k_dim` | 16 | 内积公共维度 $K$，须满足 $K \ge 1$ |
| `[74:56]` | `a_base_addr` | 19 | 矩阵 $A$ 在 CMEM 中的起始字节地址（强制 8B 对齐） |
| `[93:75]` | `b_base_addr` | 19 | 矩阵 $B$ 在 CMEM 中的起始字节地址（强制 64B 对齐） |
| `[110:94]` | `a_tile_stride` | 17 | **以 8 字节为单位**的步长：GEMM 中相邻 $M$-Tile 地址间隔（紧凑排布下等于 `k_dim`）；GEMV 忽略 |
| `[127:111]` | `b_tile_stride` | 17 | **以 64 字节为单位**的步长：相邻 $N$-Tile 地址间隔（紧凑排布下等于 $\lceil K/8 \rceil$） |

上游须保证 A、B 基址分别按 8 B、64 B 对齐。RTL 直接装载基址，地址运算只保留低 19 位，超出 512 KiB 时回绕，不检查对齐或越界。

> **硬件地址递增约定（无乘法器实现）：**  
> 内部字节地址计算直接采用基址累加与移位，避免在控制通路引入硬件乘法器：
> * $A$ 第 $m_t$ 个 $M$-Tile 基址：`a_base_addr + (m_t * a_tile_stride << 3)`
> * $B$ 第 $n_t$ 个 $N$-Tile 基址：`b_base_addr + (n_t * b_tile_stride << 6)`  
> （RTL 中每完成一个 Tile 直接累加 `stride << 3` 或 `stride << 6`。）

---

## 4. CMEM 数据排布与输出序列约定

在真实 AI 芯片中，TMA/DMA 在将数据从片外 LPDDR 搬入本地 CMEM 时会完成分块重排（Tile Packing）。V1 约定 CMEM 中已存放打包后的分块数据，以消除硬件非对齐拼接开销。

### 4.1 权重矩阵 $B[K, N]$ 排布（GEMM 与 GEMV 严格通用）

* 将 $N$ 维按每 8 列切分为 $N_T = \lceil N / 8 \rceil$ 个 $N$-Tile（$n_t \in [0, N_T - 1]$）。
* 将 $K$ 维按每 8 行切分为 $K_G = \lceil K / 8 \rceil$ 个 64 字节块（$k_g \in [0, K_G - 1]$）。
* 每个 64 字节（512-bit）存储行内部按小端存放一个 $8 \times 8$ 子块：子行 $r \in [0,7]$、列 $j \in [0,7]$ 的元素 $B[8 k_g + r, 8 n_t + j]$ 位于 `cmem_b_rdata[64*r + 8*j +: 8]`。
* **越界容错约定**　当 $8 k_g + r \ge K$ 时，CMEM 原始字节允许为任意非零脏数据。GEMM 跳过越界子行，尾块最后一个有效输入拍即弹出该块。GEMV 在乘法前将相应的 A 通道和 B 子行同时置为 `8'sd0`。

### 4.2 输入矩阵 $A$ 排布

* **GEMM 模式（$A[M, K]$，8 行条带列优先）：**
  * 将 $M$ 维按每 8 行切分为 $M_T = \lceil M / 8 \rceil$ 个 $M$-Tile（$m_t \in [0, M_T - 1]$）。
  * 每个 $M$-Tile 内沿 $K$ 维连续存放 $K$ 个 8 字节字。第 $k$ 个字（64-bit）内，通道 $i \in [0,7]$ 存放元素 $A[8 m_t + i, k]$，位于 `cmem_a_rdata[8*i +: 8]`。
* **GEMV 模式（$A[1, K]$，一维线性向量）：**
  * 沿 $K$ 维连续存放 $K_G = \lceil K / 8 \rceil$ 个 8 字节字。第 $k_g$ 个字中通道 $i \in [0,7]$ 存放 $A[0, 8 k_g + i]$，位于 `cmem_a_rdata[8*i +: 8]`。
  * 当 $8 k_g + i \ge K$ 时，硬件强制屏蔽为 `8'sd0`。

### 4.3 参考打包代码（用于 Golden Model 与激励生成）

```python
import numpy as np

def pack_a_gemm(A: np.ndarray) -> bytes:
    """A: int8[M, K] -> 按 8 行条带打包，每 M-Tile 占 K * 8 字节"""
    M, K = A.shape
    M_pad = ((M + 7) // 8) * 8
    A_p = np.zeros((M_pad, K), dtype=np.int8)
    A_p[:M, :] = A
    return A_p.reshape(M_pad // 8, 8, K).transpose(0, 2, 1).tobytes()

def pack_a_gemv(A: np.ndarray) -> bytes:
    """A: int8[1, K] -> 线性补齐至 8 字节倍数"""
    K = A.shape[1]
    K_pad = ((K + 7) // 8) * 8
    A_p = np.zeros((K_pad,), dtype=np.int8)
    A_p[:K] = A[0]
    return A_p.tobytes()

def pack_b(B: np.ndarray) -> bytes:
    """B: int8[K, N] -> GEMM/GEMV 通用，每 N-Tile 占 ceil(K/8) * 64 字节"""
    K, N = B.shape
    K_pad = ((K + 7) // 8) * 8
    N_pad = ((N + 7) // 8) * 8
    B_p = np.zeros((K_pad, N_pad), dtype=np.int8)
    B_p[:K, :N] = B
    return B_p.reshape(K_pad, N_pad // 8, 8).transpose(1, 0, 2).tobytes()
```

### 4.4 输出数据流顺序（Scoreboard 逐拍比对基准）

无论处于哪种计算模式，流式输出节拍严格遵循 **M-Tile 外循环 $\rightarrow$ N-Tile 中循环 $\rightarrow$ Tile 内行号升序** 的确定性顺序：

* **GEMM 模式：**
  * 外循环 $m_t = 0 \dots \lceil M/8 \rceil - 1$，有效行数 `valid_rows = min(8, M - 8*m_t)`。
  * 中循环 $n_t = 0 \dots \lceil N/8 \rceil - 1$，有效列数 `valid_cols = min(8, N - 8*n_t)`。
  * 内排空循环 $r = 0 \dots \text{valid\_rows} - 1$：每拍输出 1 行（256-bit），对应结果 $D[8 m_t + r, 8 n_t + 0 \dots 7]$。超出 $M$ 的尾部行**不输出**；超出 $N$ 的尾部通道将 `out_lane_mask[j]` 置 0 且数据驱动为 `32'd0`。
* **GEMV 模式：**
  * 等价于 $M_{\text{eff}} = 1$（仅 $m_t = 0, r = 0$），沿 $n_t = 0 \dots \lceil N/8 \rceil - 1$ 每完成一个 $N$-Tile 输出 1 拍，对应 $D[0, 8 n_t + 0 \dots 7]$。
* **总输出拍数统一公式：**

$$\text{Total Beats} = M_{\text{eff}} \times \lceil N / 8 \rceil$$

`out_last` 仅在最后一拍置 1。

---

## 5. 双模式微架构复用与数据流

同一套 $8 \times 8$ 处理单元阵列（`PE(i, j)`，$i \in [0,7]$ 为行号，$j \in [0,7]$ 为列号）通过模式多路选择器（MUX）复用同一组 64 个 INT8 乘法器，实现两种计算通路：

| 微架构单元 | GEMM 模式（`mode=0`，Output Stationary） | GEMV 模式（`mode=1`，8 路并行点积） |
| :--- | :--- | :--- |
| **A 数据喂入** | 64-bit 拆为 8 行，经三角错拍缓存（Skew FIFO），行 $i$ 延迟 $i$ 拍送入 `PE(i, 0)` 并逐拍向右接力 | 64-bit 绕过错拍缓存，通道 $i$（$A[0, 8 k_g + i]$）直接水平广播给第 $i$ 行全部 8 个 PE |
| **B 数据喂入** | 每个有效输入拍从预取 FIFO 队首块选取 1 行（64-bit），经列向错拍缓存，列 $j$ 延迟 $j$ 拍送入 `PE(0, j)` 并向下接力 | 512-bit 绕过错拍缓存，子块内字节 $(i, j)$ 直接并行送入对应的 `PE(i, j)` |
| **PE 乘加行为** | `PE(i, j)` 计算 $a \times b$ 并累加至本地 32-bit 寄存器 `acc[i][j]` | `PE(i, j)` 仅计算 `prod[i][j] = a * b`（无效 $k$ 通道屏蔽为 0），不更新本地 `acc` |
| **归约与累加** | 最后一个乘积在 `PE(7, 7)` 累加完成后，按行从 `acc[r][0..7]` 逐拍排空送入输出 FIFO | 每列 $j$ 的 8 个乘积 `prod[0..7][j]` 进入 2 级流水 8-to-1 加法树，结果累加至列累加器 `col_acc[j]` |
| **单 Tile 理想阵列周期** | $K + 14$ 拍，含 $K$ 拍喂入和 14 拍波前传播 | $K_G + 2$ 拍，第一级加法与喂入重叠，末拍后再经第二级加法和列累加 |

阵列峰值为 64 MAC/拍。表中理想阵列周期从首拍有效输入算至最后一次累加更新，首尾均计入，假设阵列不停顿。控制器随后用 1 拍切换到排空状态，再向输出 FIFO 写入 `valid_rows` 拍（GEMV 为 1 拍）。

**接口延迟**按上升沿之差计算。以 `task_valid && task_ready` 握手为 $t_0$，以同一任务的 `out_valid && out_ready && out_last` 握手为 $t_1$。若空闲时接收单个任务，两路 CMEM 始终授权、固定 1 拍返回且下游始终就绪，V1 首次读握手在 $t_0+2$，首次喂入在 $t_0+4$。计入预取、Tile 切换与排空后，两种模式的理想延迟分别为

* GEMM 模式下 $t_1-t_0=2+N_T[M_T(K+17)+M]$。
* GEMV 模式下 $t_1-t_0=2+N_T(K_G+6)$。

`task_done` 在 $t_1+1$ 采样为高。实测利用率按 $M_{\mathrm{eff}}NK/[64(t_1-t_0)]$ 计算，使用实际握手时刻，计入排队和反压造成的等待。

---

## 6. 核心时序与协议约定

### 6.1 握手稳定性规则（Valid-Ready Contract）

1. 除复位取消外，`task_valid` 与 `out_valid` 一旦拉高，须保持到对应握手沿，期间关联载荷（`task_desc`、`out_data`、`out_lane_mask`、`out_last`、`out_task_id`）保持稳定。
2. **防组合环路约束：** `out_valid` 严禁组合逻辑依赖 `out_ready`；`task_ready` 严禁组合逻辑依赖 `task_valid`。
3. 任务 FIFO 满时允许上游保持 `task_valid=1`，输出 FIFO 空时允许下游保持 `out_ready=1`。仅握手时传输。相邻两拍若均满足 `out_valid && out_ready && out_last`，则随后两拍各报告一次完成，即使两条任务 ID 相同。

### 6.2 CMEM 读响应时序与反压冻结（Global Pipeline Stall）

1. A、B 请求在等待授权时保持 `req` 和地址稳定。若期间没有复位，周期 $T+1$ 的 `rvalid` 当且仅当周期 $T$ 发生 `req && gnt` 时为高，`rdata` 同拍有效。
2. 输出 FIFO 满，或阵列需要新输入但任一预取 FIFO 为空时，控制器拉低 `pipe_en`。除复位与 Tile 切换清空外，冻结期间错拍寄存器、PE 接力寄存器、累加器与 GEMV 加法树流水级保持不变。
3. 两路各有 4 个预取槽位，队内数据和在途读共同占用。输出 FIFO 满时停止新请求，先前已握手的响应仍须按期入队。

### 6.3 累加器清零与背靠背任务切换

1. **Tile 内首拍覆盖清零**　GEMM 模式下，每个新 Tile 的首拍标志 `arr_in_clear` 随 A 数据经过行向错拍缓存，再沿 PE 行向右传播，确保每个 `PE(i, j)` 在其第 $k = 0$ 拍直接以 `prod` 覆盖旧值。GEMV 模式下，每个新 $N$-Tile 的 $k_g = 0$ 拍到达累加级时，直接以加法树结果覆盖 `col_acc[j]`。
2. 当前任务的末拍写入输出 FIFO 时，控制器可在同一上升沿装入任务 FIFO 中的下一条任务。前一任务的完成通知仍以末拍被下游接收的时刻为准。

---

## 7. V1 验证签核检查点（Verification Plan 基线）

V1 的 6 类检查点由 cocotb 功能回归、可选的 SVA 和独立的形式验证覆盖。具体命令及证明范围见[验证说明](cmxm_verification.md)。

| 编号 | 验证类别 | 关键激励场景 | 检查点 / 断言判据 |
| :--- | :--- | :--- | :--- |
| **VP-01** | **边界尺寸（Corner Shapes）** | $M/N/K = 1$（最小单元素）；$K = 7, 8, 9$（跨 64B 块边界）；$M, N = 1, 7, 8, 9, 15, 16, 17$ | 输出总拍数严格等于 $M_{\text{eff}} \times \lceil N/8 \rceil$；与 Golden Model 逐比特一致 |
| **VP-02** | **数值极值（Arithmetic）** | 全 `0`、`+127 / -128` 棋盘交替、全 `-128`，两种模式均覆盖最大合法 $K=65535$ 的全 `-128` 输入 | `(-128) * (-128)` 精确得 `+16384`，最大长度时每个有效输出为 `1073725440`，与宽位整数参考值逐项一致 |
| **VP-03** | **越界脏数据屏蔽（OOB Masking）** | 在 CMEM 的 $K$ 维与 $N$ 维填充区刻意写入 `0x5A` / `0x80` 等随机非零脏数据 | 结果不受脏数据污染；`out_lane_mask[j] == 0` 对应输出通道恒为 `32'd0` |
| **VP-04** | **随机反压压力（Backpressure）** | 两路读授权与下游就绪独立随机变化，覆盖轻、中、重度停顿及两组非对称反压 | 各组任务在测试时限内完成，冻结与恢复时无错拍、无丢数、无重复累加 |
| **VP-05** | **背靠背混合切换（Back-to-Back）** | 连续提交 6 条任务，含 `GEMM → GEMV → GEMV → GEMM`，使用不同步长与任务 ID | 模式切换无残留累加值，`out_task_id` 与 `task_done_id` 按接收顺序报告 |
| **VP-06** | **协议检查** | 在途读或排空阻塞时复位，长反压使 7 条任务占满队列，随后连续交付并复用 ID | 阻塞时保持载荷，读响应与完成通知各自精确延后一拍。复位取消旧事务，任务数量与交付顺序正确 |

**VP-02** 中，任一合法 INT8 点积及其部分和的绝对值均不超过 $65535\times 128^2=1\,073\,725\,440<2^{31}$，因此合法描述符无法触发 INT32 回绕。最大 $K$ 时 B 的一个列块占满 512 KiB CMEM，可将整片 CMEM 填充为 `0x80`，令 A 和 B 共享基址 0，分别验证 GEMM 与 GEMV。
