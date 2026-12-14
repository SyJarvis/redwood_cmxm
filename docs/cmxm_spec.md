# Redwood CMXM V1 迷你架构规格书

> **文档编号：** SPEC-CMXM-001  
> **顶层模块：** `cmxm_top`  
> **版本号：** V1.0（基线冻结）  
> **目标实现与验证栈：** SystemVerilog / Verilator + cocotb / UVM  

---

## 1. 概述与设计范围

**CMXM（Core Matrix Multiply Engine）** 是 Redwood 单个 Tile 内的核心张量计算引擎（Tensor Engine）。本规格书定义 V1 版本的净室复现基线：对齐 Redwood Nano 单 Tile 64 个 INT8 MAC 的核心算力配比，通过一套可复用的 $8 \times 8$ INT8 乘加阵列，同时支持 **Systolic GEMM**（Prefill 阶段）与 **高利用率并行 GEMV**（单 Batch Decode 阶段）。

| 规格项 | V1 设定值 | 设计说明 |
| :--- | :--- | :--- |
| **顶层模块名** | `cmxm_top` | 同步单时钟域设计，所有接口在 `clk` 上升沿采样 |
| **物理阵列规模** | $8 \times 8$（64 个 INT8 MAC） | 固定参数 `ARRAY_M = 8`, `ARRAY_N = 8` |
| **输入精度** | 有符号 `INT8`（补码，$-128 \sim +127$） | 单次乘积内部位宽为有符号 16-bit |
| **累加与输出精度** | 有符号 `INT32`（补码） | 溢出采用标准 32-bit 补码回绕（Wrap-around），V1 不做饱和截断 |
| **支持运算模式** | `mode=0`：GEMM；`mode=1`：GEMV | 共享同一套 64 个乘法器与 $B$ 矩阵存储排布 |
| **片上存储寻址空间** | 512 KB（`ADDR_W = 19`） | 对齐 Redwood 单 Tile 本地 CMEM 容量 |
| **维度支持范围** | $M, N, K \in [1, 65535]$ | 支持任意非 8 倍数尺寸，硬件自动切块与尾部屏蔽 |
| **V1 显式裁剪项** | 无激活/量化后处理、无影子寄存器重叠 | 后处理归属下游 CVXM；Tile 间波前重叠留作 V2 优化 |

---

## 2. 顶层接口信号定义

所有信号均在 `clk` 上升沿采样；`rst_n` 为低电平有效异步复位、同步释放。下表方向均以 `cmxm_top` 模块自身为视角。

### 2.1 时钟、复位与状态信号

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `clk` | Input | 1 | 系统主时钟 |
| `rst_n` | Input | 1 | 低电平有效复位 |
| `busy` | Output | 1 | 高电平表示内部任务队列或计算流水线存在未完成任务 |
| `task_done` | Output | 1 | 单周期高脉冲；在某任务最后一拍输出被下游接收后的下一拍拉高 |
| `task_done_id` | Output | 4 | 与 `task_done` 同拍有效，标识刚完成的任务 ID |

### 2.2 任务控制接口（来自 CTM / SE）

采用标准 `valid/ready` 握手协议。模块内部集成深度为 2 的任务描述符 FIFO，支持在当前任务排空阶段提前接收下一条背靠背任务。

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

> **架构设计注记（为什么 B 端口位宽为 512-bit）：**  
> 在 GEMV 模式下，每个时钟周期 64 个 MAC 需要 64 个独立权重，512-bit 带宽可保证单 Batch 推理达到 **100% MAC 利用率**；而在 GEMM 模式下，CMXM 每 8 拍才发起 1 次 512-bit 读取并缓存在内部 8 行 Line Buffer 中逐拍消费，等效节省 $7/8$ 的 SRAM 访问功耗，且两种模式共享同一套硬件端口与权重存储格式。

### 2.4 流式结果输出接口（去往 CVXM）

采用类 AXI-Stream 协议，每拍输出 8 个 INT32 结果（256-bit）。

| 信号名 | 方向 | 位宽 | 功能说明 |
| :--- | :--- | :--- | :--- |
| `out_valid` | Output | 1 | 输出数据有效 |
| `out_ready` | Input | 1 | 下游 CVXM 就绪（拉低触发反压冻结） |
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
* **越界容错约定：** 当 $8 k_g + r \ge K$ 时，CMEM 原始字节允许为任意非零脏数据，**CMXM 硬件必须在进入乘法器前强制屏蔽为 `8'sd0`**。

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
| **B 数据喂入** | 512-bit 读入内部 8 行 Line Buffer，每拍吐出 1 行（64-bit），经列向错拍缓存，列 $j$ 延迟 $j$ 拍送入 `PE(0, j)` 并向下接力 | 512-bit 绕过错拍缓存，子块内字节 $(i, j)$ 直接并行送入对应的 `PE(i, j)` |
| **PE 乘加行为** | `PE(i, j)` 计算 $a \times b$ 并累加至本地 32-bit 寄存器 `acc[i][j]` | `PE(i, j)` 仅计算 `prod[i][j] = a * b`（无效 $k$ 通道屏蔽为 0），不更新本地 `acc` |
| **归约与累加** | 全部 $K$ 拍计算结束后，按行从 `acc[r][0..7]` 逐拍排空送入输出 FIFO | 每列 $j$ 的 8 个乘积 `prod[0..7][j]` 进入 2 级流水 8-to-1 加法树，结果累加至列累加器 `col_acc[j]` |
| **单 Tile 理想周期** | 计算 $K + 14$ 拍 + 排空 `valid_rows` 拍（V1 无波前重叠） | 输入 $\lceil K/8 \rceil$ 拍 + 加法树及累加 3 拍 + 输出 1 拍 |

---

## 6. 核心时序与协议约定

### 6.1 握手稳定性规则（Valid-Ready Contract）

1. `task_valid` 与 `out_valid` 一旦拉高，在对应的 `ready` 信号采样为高之前，必须保持为高且所有关联数据与边带信号（`task_desc`、`out_data`、`out_lane_mask`、`out_last`、`out_task_id`）严禁跳变。
2. **防组合环路约束：** `out_valid` 严禁组合逻辑依赖 `out_ready`；`task_ready` 严禁组合逻辑依赖 `task_valid`。

### 6.2 CMEM 读响应时序与反压冻结（Global Pipeline Stall）

1. **固定读延迟：** 若周期 $T$ 发生 `cmem_*_req && cmem_*_gnt`，则对应的 `cmem_*_rvalid` 与 `cmem_*_rdata` 必须在周期 $T+1$ 返回。
2. **全局流水线冻结（`pipe_en`）：** 当下游输出 FIFO 满（即将覆盖未写出结果），或计算阵列需消费新数据但上游 CMEM 因 `gnt == 0` 导致预取缓存为空时，控制单元拉低全局使能 `pipe_en`。
3. **冻结期间行为：** `pipe_en == 0` 期间，错拍寄存器、PE 接力寄存器、累加器与 GEMV 加法树流水级必须完全冻结，严禁丢数或对同一输入重复累加。
4. **Skid Buffer 保护：** 当下游满时停止发起新的 `cmem_*_req`；若前一拍已握手成功且本拍正好冻结，须由输入侧 Skid Buffer（配合在途信用计数）接住返回的 `rdata`，确保零丢数。

### 6.3 累加器清零与背靠背任务切换

1. **Tile 内首拍覆盖清零：** GEMM 模式下，每个新 Tile 的首拍清零标志 `acc_clear` 必须随数据同步经过行/列错拍打拍，确保每个 `PE(i, j)` 在其第 $k = 0$ 拍直接以 `prod` 覆盖旧值。GEMV 模式下，每个新 $N$-Tile 的 $k_g = 0$ 拍到达累加级时，直接以加法树结果覆盖 `col_acc[j]`。
2. **无缝背靠背切换（Back-to-Back）：** 当任务 FIFO 非空（例如前一条为 GEMM，紧接着一条为 GEMV）时，控制 FSM 在当前任务最后一拍排空送入输出 FIFO 后，允许在下一周期立即清零内部计数器并启动新任务，无需软件插入空闲周期或软复位。

---

## 7. V1 验证签核检查点（Verification Plan 基线）

在搭建 UVM 或 Verilator + cocotb 验证环境时，以下 6 类检查点作为 V1 功能覆盖与断言签核的强制基线：

| 编号 | 验证类别 | 关键激励场景 | 检查点 / 断言判据 |
| :--- | :--- | :--- | :--- |
| **VP-01** | **边界尺寸（Corner Shapes）** | $M/N/K = 1$（最小单元素）；$K = 7, 8, 9$（跨 64B 块边界）；$M, N = 1, 7, 8, 9, 15, 16, 17$ | 输出总拍数严格等于 $M_{\text{eff}} \times \lceil N/8 \rceil$；与 Golden Model 逐比特一致 |
| **VP-02** | **数值极值（Arithmetic）** | 全 `-128` 矩阵乘；全 `0` 矩阵；`+127 / -128` 棋盘交替；超长 $K$ 触发 INT32 补码回绕 | `(-128) * (-128)` 精确得 `+16384` 无符号位错误；回绕行为与 32-bit 补码模型一致 |
| **VP-03** | **越界脏数据屏蔽（OOB Masking）** | 在 CMEM 的 $K$ 维与 $N$ 维填充区刻意写入 `0x5A` / `0x80` 等随机非零脏数据 | 结果不受脏数据污染；`out_lane_mask[j] == 0` 对应输出通道恒为 `32'd0` |
| **VP-04** | **随机反压压力（Backpressure）** | `out_ready`、`cmem_a_gnt`、`cmem_b_gnt` 三路按 10% / 50% / 90% 概率独立随机拉低 | 冻结与恢复过程无错拍、无丢数、无重复累加；高负载下无死锁 |
| **VP-05** | **背靠背混合切换（Back-to-Back）** | 连续满载灌入 `GEMM -> GEMV -> GEMV -> GEMM` 任务流，随机配置 `stride` 与 `task_id` | 模式切换无残留脏累加值；`out_task_id` 与 `task_done_id` 顺序严格匹配 |
| **VP-06** | **协议断言（SVA Checks）** | 贯穿所有定向与受限随机回归测试，覆盖异步复位与正常运行时段 | `valid && !ready` 时 payload 稳定；`task_done` 严格滞后 `out_last` 握手 1 拍；复位归零 |