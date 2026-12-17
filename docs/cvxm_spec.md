# Redwood CVXM V1 架构与规格草案

> **文档编号：** SPEC-CVXM-001  
> **顶层模块：** `cvxm_top`  
> **状态：** V0.1 架构草案（面向单 Tile NPU 闭环与 Triton 编译器对接）  
> **关联文档：** [CMXM V1 规格书](cmxm_spec.md)、[ResNet-18 协同计算方案](cmxm_resnet18.md)

---

## 1. 概述与设计定位

**CVXM（Core Vector & Post-Processing Engine）** 是 Redwood 单个 Tile 内与 [CMXM](cmxm_spec.md) 配对的向量与后处理引擎。

在 V1 基线中，CMXM 仅负责 `INT8 × INT8 → INT32` 矩阵乘并将结果以 256-bit（8 × INT32）流式输出，反量化、偏置、BN、激活、残差加、重量化以及 Softmax/LayerNorm 全部回退给主机 CPU。CVXM 的核心目标是用**一套 8-lane（256-bit）FP32 SIMD 流水线**补齐片内计算闭环，同时支撑两种工作模式：

1. **Stream-Fused 后处理模式（直连 CMXM）**：直接消费 CMXM 的 256-bit 流式输出，在单趟流水线内完成 `INT32 → FP32` 反量化、`scale/bias`、可选残差加/部分和累加、激活函数、以及结果写回 CMEM（`FP32` 或重量化为 `INT8`）。
2. **Standalone 通用向量模式（独立访存 CMEM）**：从 CMEM 读取向量数据，执行通用逐元素运算、行内规约（`Sum` / `Max` / `AbsMax`）及超越函数（`Exp` / `Rsqrt`），覆盖残差连接、BN、LayerNorm、Softmax 与动态量化。

| 规格项 | V1 设定值 | 设计说明 |
| :--- | :--- | :--- |
| **顶层模块名** | `cvxm_top` | 同步单时钟域设计，与 `cmxm_top` 共用 `clk` / `rst_n` |
| **向量计算宽度** | **8-lane FP32（256-bit/拍）** | 与 CMXM 每拍输出 8 个 INT32（256-bit）1:1 匹配 |
| **内部算术精度** | IEEE 754 `FP32`（累加/算术）+ `INT32`（可选整数累加） | 避免定点移位近似在 Softmax/LayerNorm 和动态量化中的精度损失 |
| **输入源** | `mode=0`：CMXM AXI-Stream；`mode=1/2`：CMEM 读口 | 两种模式复用同一套 8-lane FP32 ALU 与写回通路 |
| **输出去向** | 写回本地 **CMEM（512 KiB，`ADDR_W = 19`）** | 补齐 CMXM V1 不写回 CMEM 的缺口，使 Tile 内形成完整数据闭环 |
| **输出格式** | `FP32`（32 B/拍）、`INT32`（32 B/拍）、`INT8`（8 B/拍） | 支持浮点中间特征、K-split 部分和、以及下一层 W8A8 量化输入 |
| **任务描述方式** | 扁平 **256-bit `task_desc`**，Valid-Ready 推入 FIFO | 延续 CMXM 无配置寄存器槽位分配的简洁风格，对编译器友好 |

---

## 2. 双模式微架构与数据通路

### 2.1 整体数据流

```text
   CMXM 流式输出 (256-bit, 8×INT32)        CMEM 读口 A / B (256-bit)
                │                                    │
                ▼                                    ▼
         [ INT32 → FP32 ] ◄──── (bypass 若输入已是 FP32 / 走 INT32 累加)
                │                                    │
                └──────────────► MUX ◄───────────────┘
                                  │  (8-lane FP32)
                                  ▼
                ┌──────────────────────────────────────┐
                │ Stage 1: 反量化 / 仿射变换 (8× FMA)    │  ◄── param (scale, bias)
                │   y = x * scale + bias               │
                └─────────────────┬────────────────────┘
                                  ▼
                ┌──────────────────────────────────────┐
                │ Stage 2: 逐元素 / 残差融合 (8× ALU)    │  ◄── CMEM 读口 B (残差/旧部分和)
                │   add / sub / mul / max / min        │
                └─────────────────┬────────────────────┘
                                  ▼
                ┌──────────────────────────────────────┐
                │ Stage 3: 激活 / 超越函数 (Act + SFU)  │
                │   ReLU / Clamp / Exp / Rsqrt / SiLU  │
                └─────────────────┬────────────────────┘
                                  ├──────────────────────────► [ 8-to-1 规约树 ]
                                  ▼                            Sum / Max / AbsMax
                ┌──────────────────────────────────────┐       (写回标量寄存器/CMEM)
                │ Stage 4: 可选重量化 (FP32 → INT8)     │
                │   q = clamp(round(y * inv_s), -128..127)
                └─────────────────┬────────────────────┘
                                  ▼
                ┌──────────────────────────────────────┐
                │ Stage 5: 打包与写回控制器             │
                │   按 out_lane_mask 生成字节写使能     │
                └─────────────────┬────────────────────┘
                                  ▼
                       CMEM 写口 D (256-bit + 32-bit wstrb)
```

### 2.2 关键微架构取舍

1. **与 CMXM 吞吐严格匹配**：CMXM 排空时每拍吐出 1 行 8 个 INT32；CVXM 的 Stage 1–5 采用全流水设计，理想吞吐同样为 **8 元素/拍**。当下游 CMEM 写口无冲突时，`in_ready` 可持续为高，不给 CMXM 带来额外反压；若 CMEM 发生写反压，CVXM 拉低 `in_ready`，触发 CMXM 原有的 `pipe_en` 全局冻结机制，保证零丢数。
2. **反量化与重量化合并**：
   - **纯反量化（输出 `FP32`）**：$y_j = \operatorname{FP32}(D_j) \cdot s_j + b_j$，其中 $s_j = s_x \cdot s_{w,j}$ 为合并后的浮点 scale（支持 per-tensor 广播或 per-channel 按列读取）。
   - **一步重量化（输出 `INT8`）**：若无中间残差加/非线性，可将 $s_{\text{in}} / s_{\text{out}}$ 提前折合进 Stage 1 的 `scale`，在 Stage 4 直接做 RNE（Round-to-Nearest-Even）舍入与 $[-128, 127]$（或对称 $[-127, 127]$）饱和截断；若中间有残差加或非齐次激活，则 Stage 1 输出真实浮点，Stage 4 再乘以 `inv_out_scale` 量化回 `INT8`。
3. **SFU（超越函数）面积折中**：
   - `ReLU` / `Clamp` 为 8-lane 单拍组合逻辑，零额外延迟。
   - `Exp`、`Rcp`、`Rsqrt`（支撑 Softmax、LayerNorm、SiLU/GELU）采用**分段二次多项式 LUT**；V1.5 阶段可配置为 2-lane 或 4-lane 时分复用（吞吐 2–4 元素/拍），大幅压缩面积，同时保持 FP32 精度误差在 $1\text{–}2\ \text{ULP}$ 内。
4. **8-to-1 规约树（Reduce）**：
   - 支持 `SUM`、`MAX`、`ABSMAX` 三种模式。
   - `ABSMAX` 可作为**旁路监听器**在 Stream 模式下顺手开启：在写回当前层浮点结果的同时，免费统计出整个张量（或每一行）的 $\max|y|$，供控制核直接算出下一层的动态量化步长 $s_x = \max|y|/127$，免去再扫一遍 CMEM。

---

## 3. 顶层接口信号定义

所有信号在 `clk` 上升沿采样，`rst_n` 为低电平有效异步复位、同步释放。

### 3.1 时钟、复位与状态

| 信号名 | 方向 | 位宽 | 说明 |
| :--- | :--- | :--- | :--- |
| `clk` | Input | 1 | 系统主时钟 |
| `rst_n` | Input | 1 | 低电平有效复位 |
| `busy` | Output | 1 | 存在已接收且尚未写回末拍的任务时为高 |
| `task_done` | Output | 1 | 前一拍有任务末拍写回握手完成时为高（1 拍脉冲） |
| `task_done_id` | Output | 4 | 与 `task_done` 同拍有效，标识刚完成的任务 ID |
| `stat_scalar_valid` | Output | 1 | 任务完成时若开启规约/AbsMax，指示标量统计结果有效 |
| `stat_scalar_data` | Output | 32 | 规约最终结果（FP32 `SUM` / `MAX` / `ABSMAX`） |

### 3.2 任务控制接口（来自 SE / CTM）

| 信号名 | 方向 | 位宽 | 说明 |
| :--- | :--- | :--- | :--- |
| `task_valid` | Input | 1 | 上游任务描述符有效 |
| `task_ready` | Output | 1 | CVXM 任务 FIFO（深度 2）非满 |
| `task_desc` | Input | 256 | 扁平任务描述符（位域见第 4 节） |

### 3.3 上游 CMXM 流式输入接口（与 `cmxm_top` 直连）

完全对齐 [cmxm_spec.md](cmxm_spec.md#L75-L86) §2.4：

| 信号名 | 方向 | 位宽 | 说明 |
| :--- | :--- | :--- | :--- |
| `in_valid` | Input | 1 | 对接 `cmxm_top.out_valid` |
| `in_ready` | Output | 1 | 对接 `cmxm_top.out_ready`（不得组合依赖 `in_valid`） |
| `in_data` | Input | 256 | 对接 `cmxm_top.out_data`（8 个有符号 INT32） |
| `in_lane_mask` | Input | 8 | 对接 `cmxm_top.out_lane_mask`（$N$ 维尾列屏蔽） |
| `in_last` | Input | 1 | 对接 `cmxm_top.out_last` |
| `in_task_id` | Input | 4 | 对接 `cmxm_top.out_task_id` |

### 3.4 本地存储 CMEM 读写接口

| 信号名 | 方向 | 位宽 | 说明 |
| :--- | :--- | :--- | :--- |
| `cmem_r0_req` / `gnt` | Out / In | 1 / 1 | 读口 0：Standalone 源操作数 A，或 Stream 模式 `scale`/`bias` 参数 |
| `cmem_r0_addr` | Output | 19 | 字节地址（FP32 按 32B 对齐，INT8 按 8B 对齐） |
| `cmem_r0_rvalid` / `rdata` | In / In | 1 / 256 | 读口 0 返回数据（8×FP32 或 32×INT8） |
| `cmem_r1_req` / `gnt` | Out / In | 1 / 1 | 读口 1：第二操作数 B（残差输入、旧部分和、或逐元素右操作数） |
| `cmem_r1_addr` | Output | 19 | 字节地址 |
| `cmem_r1_rvalid` / `rdata` | In / In | 1 / 256 | 读口 1 返回数据 |
| `cmem_w_req` / `gnt` | Out / In | 1 / 1 | 写口 D：计算结果写回 CMEM |
| `cmem_w_addr` | Output | 19 | 写字节地址 |
| `cmem_w_data` | Output | 256 | 写数据（8×FP32 占 256-bit；8×INT8 位于低 64-bit 并按地址对齐移位） |
| `cmem_w_strb` | Output | 32 | 字节写使能，由 `in_lane_mask`（或尾部 $N$ 掩码）自动展开，保证不覆盖越界内存 |

---

## 4. 任务描述符格式（256-bit `cvxm_task_desc`）

沿用 CMXM “单条扁平描述符 + 无配置寄存器分家”的设计原则，将模式、开关、维度、地址与步长打包在 256 bit 内：

| 位域 | 字段名 | 位宽 | 说明 |
| :--- | :--- | :--- | :--- |
| `[3:0]` | `task_id` | 4 | 任务 ID，透传至 `task_done_id` |
| `[5:4]` | `exec_mode` | 2 | `0`: Stream-Fused（直连 CMXM）；`1`: Standalone 逐元素；`2`: Standalone 规约；`3`: 保留 |
| `[9:6]` | `ew_op` | 4 | Stage 2 操作：`0` NOP、`1` ADD、`2` SUB、`3` MUL、`4` MAX、`5` MIN、`6` INT32_ADD（K-split 累加） |
| `[12:10]` | `act_op` | 3 | Stage 3 激活/SFU：`0` NONE、`1` RELU、`2` CLAMP、`3` EXP、`4` RSQRT、`5` SILU、`6` GELU |
| `[14:13]` | `reduce_op` | 2 | 规约/旁路统计：`0` OFF、`1` SUM、`2` MAX、`3` ABSMAX |
| `[16:15]` | `src_dtype` | 2 | 源数据类型：`0` INT32（CMXM 默认）、`1` FP32、`2` INT8 |
| `[18:17]` | `dst_dtype` | 2 | 输出数据类型：`0` FP32、`1` INT8（对称 $[-127,127]$）、`2` INT8（完整 $[-128,127]$）、`3` INT32 |
| `[20:19]` | `scale_mode` | 2 | `0` 关闭、`1` per-tensor（标量 `imm_scale`）、`2` per-channel（按列从 `param_addr` 读）、`3` per-row |
| `[21]` | `bias_en` | 1 | `1`：从 `param_addr` 对应偏移读取每列 FP32 `bias` |
| `[22]` | `requant_en` | 1 | `1`：Stage 4 乘以 `imm_inv_out_scale` 后量化输出 `INT8` |
| `[23]` | `dst_layout` | 1 | `0`：线性行优先 `[M, N]` 写回；`1`：按 CMXM GEMM A 矩阵 8 行条带打包写回（可选优化） |
| `[39:24]` | `m_dim` | 16 | 行数 $M \in [1, 65535]$（Stream 模式下须与对应 CMXM 任务的 $M_{\text{eff}}$ 一致） |
| `[55:40]` | `n_dim` | 16 | 列数 $N \in [1, 65535]$（Stream 模式下须与对应 CMXM 任务的 $N$ 一致） |
| `[74:56]` | `src0_addr` | 19 | Standalone 源 A 在 CMEM 的基址（Stream 模式忽略） |
| `[93:75]` | `src1_addr` | 19 | 残差 / 旧部分和 / 逐元素源 B 在 CMEM 的基址 |
| `[112:94]` | `param_addr` | 19 | `scale` / `bias` 参数表在 CMEM 的基址（按列交错存放 `[scale_j, bias_j]`） |
| `[131:113]` | `dst_addr` | 19 | 结果写回 CMEM 的基址 |
| `[147:132]` | `src_row_stride` | 16 | 源矩阵行步长（单位：8 字节） |
| `[163:148]` | `dst_row_stride` | 16 | 目的矩阵行步长（单位：8 字节） |
| `[195:164]` | `imm_scale` | 32 | FP32 立即数（per-tensor `scale` 或逐元素标量常数） |
| `[227:196]` | `imm_inv_out_scale` | 32 | FP32 立即数（重量化乘数 $1/s_{\text{out}}$，或 Clamp 上界） |
| `[255:228]` | `reserved` | 28 | 保留，置 0 |

### 4.1 Stream 模式下的写回地址遍历顺序

CMXM 的输出顺序严格固定为：**M-Tile 外循环 ($m_t$) → N-Tile 中循环 ($n_t$) → Tile 内有效行 ($r$)**，总拍数 $M_{\text{eff}} \times \lceil N/8 \rceil$（见 [cmxm_spec.md](cmxm_spec.md#L166-L180) §4.4）。

CVXM 在 `exec_mode=0` 下维护同一套三重计数器 $(m_t, n_t, r)$，每收到 1 拍 `in_valid && in_ready`，其逻辑坐标为行 `row = 8*m_t + r`、列块 `col_blk = n_t`：

- **线性写回（`dst_layout=0`）**：
  - `FP32` / `INT32` 字节地址：`dst_addr + row * (dst_row_stride << 3) + (n_t << 5)`（每 8 元素 32 字节）
  - `INT8` 字节地址：`dst_addr + row * (dst_row_stride << 3) + (n_t << 3)`（每 8 元素 8 字节）
- 尾部列（$8 n_t + j \ge N$）由 `in_lane_mask[j] == 0` 直接关闭对应字节的 `cmem_w_strb`，不会污染相邻行或填充区。

---

## 5. 典型算子映射（端到端闭环验证）

### 5.1 ResNet-18 卷积块（取代原 CPU 后处理）

在 [cmxm_resnet18.md](file:///Users/mac/research/projects/kernel-agent/redwood_cmxm/docs/cmxm_resnet18.md) 中，每个残差块包含 `Conv + BN + (残差加) + ReLU + 下一层量化`。借助 CVXM：

1. **BN 离线折叠**：推理时 BN 是线性变换，直接将 BN 的 $\gamma/\sqrt{\sigma^2+\epsilon}$ 乘入 `scale`，将 $\beta - \gamma\mu/\sqrt{\sigma^2+\epsilon}$ 并入 `bias`。
2. **主支路第 1 个卷积（Conv + BN + ReLU → INT8）**：
   - 同步向 CMXM 和 CVXM 各发 1 条描述符；CVXM 配置 `exec_mode=0, scale_mode=per-channel, bias_en=1, act_op=RELU, requant_en=1, dst_dtype=INT8`。
   - 数据全程不离片，CMXM 边算边吐，CVXM 边收边写回下一层可直接使用的 `INT8` 激活。
3. **主支路第 2 个卷积（Conv + BN + 残差加 + ReLU）**：
   - CVXM 额外打开 `ew_op=ADD`、`src1_addr = shortcut_addr`、`reduce_op=ABSMAX`，一拍完成“反量化 + BN + 加捷径残差 + ReLU + 统计下一层量化所需的 `absmax`”。

### 5.2 大矩阵 K-Split 部分和累加

CMXM 单次任务不切 K；当超大矩阵无法把完整 $K$ 一次放入 512 KiB CMEM 时，软件可将 $K$ 切分为 $K_0, K_1, \dots$ 多段：
- 第 0 段：CVXM 设 `exec_mode=0, scale_mode=0, ew_op=NOP, dst_dtype=INT32`，直接将 INT32 部分和写入 CMEM 的 `acc_buf`。
- 第 $t > 0$ 段：CVXM 设 `ew_op=INT32_ADD, src1_addr=acc_buf, dst_addr=acc_buf, dst_dtype=INT32`，边读旧部分和边与 CMXM 流式输出相加写回。
- 最后一段：再打开 `scale_mode` / `act_op` / `requant_en` 输出最终结果。

### 5.3 Transformer 算子（Softmax / LayerNorm）

以行向量 `x[1, N]` 的 **Softmax** 为例，完全在 CMEM 内由 CVXM `Standalone` 模式完成（3 趟扫描）：
1. `exec_mode=2, reduce_op=MAX` → 得到标量 $m = \max_j x_j$；
2. `exec_mode=1, ew_op=SUB(imm=m), act_op=EXP, reduce_op=SUM` → 写回 $e^{x_j - m}$ 并同时统计分母 $S = \sum_j e^{x_j - m}$；
3. `exec_mode=1, ew_op=MUL(imm=1/S)` → 写回最终概率分布（或打开 `requant_en` 直接输出 `INT8`）。

---

## 6. 与 Triton / TritonNPU 编译栈的对接关系

CVXM 的引入正好补齐了 CMXM 接入 TritonNPU 的两块关键语义缺口：

| TritonNPU IR 概念 | 对应 Redwood 硬件实现 | 说明 |
| :--- | :--- | :--- |
| `ttn.mma(a, b, d)` | `CMXM` + `CVXM(Stream, pass-through/dequant)` | 解决 CMXM V1 不写回 CMEM 的问题，使结果落入 CMEM `memdesc` |
| `ttn.mma(a, b, d, c)` | `CMXM` + `CVXM(Stream, ew_op=INT32_ADD)` | 补齐 `tl.dot(a, b, acc)` 的外部累加器语义 |
| 融合 epilogue（scale/bias/ReLU） | `CVXM(Stream)` 单趟融合 | 对齐 ADA300PS 的 `TE + SDP + Elw` 定位 |
| `tt.arith` / `tt.reduce`（向量算子） | `CVXM(Standalone)` | 相当于一个 **定长 `VLEN = 256 bit`（8-lane FP32）** 的极简向量引擎，降低编译器 lowering 复杂度 |
| `ttn.mma_wait` / `ttn.async_wait` | 轮询/等待 `cvxm.task_done` | 消费方只需等 CVXM 写回 CMEM 完成，无需额外同步 CMXM |

---

## 7. 分阶段实现与验证路线

建议沿用 `redwood_cmxm` 的验证方法学（Python Golden Model → cocotb/Verilator 回归 → SVA → 形式验证 → 综合 PPA），分三阶段落地：

| 阶段 | 目标范围 | 验收里程碑 |
| :--- | :--- | :--- |
| **V1.0（最小闭环）** | `Stream-Fused` 模式：`INT32→FP32`、`scale/bias`（per-tensor & per-channel）、`ADD`/`INT32_ADD`、`ReLU`、`FP32→INT8`、`ABSMAX` 旁路、CMEM 写回 | `cmxm_top + cvxm_top` 联合仿真，ResNet-18 卷积+BN+ReLU+残差加全程片内闭环，与浮点参考逐元素对齐 |
| **V1.5（通用向量）** | `Standalone` 逐元素（`ADD/SUB/MUL/MAX`）、`SUM/MAX/ABSMAX` 规约、SFU（`EXP/RSQRT/SILU/GELU`） | 片内跑通独立 Softmax、LayerNorm 与一个完整 Transformer Block（W8A8） |
| **V2.0（系统整合）** | 接入 TMA（DDR ↔ CMEM 自动搬运与打包）、多 Bank CMEM 仲裁、`dst_layout=1`（直接打包回 CMXM A 格式） | 形成完整 Single-Tile NPU，并对接 Triton / 轻量编译器后端 |
