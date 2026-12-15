# CMXM 排程对照与逐拍记录

这三份补充测量使用 Verilator 5.048、cocotb 2.1.0，开启 SVA，独立于 [P4 七张表](../README.md)。`make benchmark` 不生成这三份文件。仿真时钟为 4 ns，两口始终授权、下一拍返回，下游始终就绪。以首条任务握手的上升沿为第 0 拍。

## 比较整块与逐行

[crossover.csv](crossover.csv) 每行对应一组 `M,N,K`。`GEMM_` 表示一条整块任务，`rows_` 表示连续 M 条单行 GEMV，两种排程分别从空闲开始计时。`first` 和 `cycles` 分别是首次、末次输出握手拍号，`done` 是最后一次完成通知拍号。`bytes` 是两口物理读量之和，按 A 口每次 8 字节、B 口每次 64 字节计，含重读与填充。

筛选 `N=8`、`K=128`，用 `GEMM_cycles − rows_cycles` 看逐行能省几拍。6 行时省 19 拍，7 行时多用 2 拍。两组的 `rows_first` 均为 24，`GEMM_first` 均为 148。若下游可以提前消费第一行，还要把这 124 拍的差距纳入考虑。读量和临界点推导见[性能评估](../../cmxm_evaluation.md)。

## 跟踪一条任务

[timeline-6.csv](timeline-6.csv) 记录 ID 6 的 15×13×19 GEMM，[timeline-7.csv](timeline-7.csv) 记录 ID 7 的 1×13×19 GEMV。`tick` 为上升沿拍号，`task_valid` 标出提交拍。两条任务的输入和行数不同。

| 信号 | 读法 |
|---|---|
| `cmem_a_req`、`cmem_b_req` | 为 1 时读取 `a_addr`、`b_addr` 对应的十六进制字节地址。`cmem_a_rvalid`、`cmem_b_rvalid` 标出响应拍。 |
| `arr_in_valid`、`arr_in_clear`、`arr_in_last` | 有效输入拍中，`clear` 和 `last` 分别标记当前 Tile 的首、末次输入。 |
| `arr_tile_done`、`out_fifo_push` | 前者可连续为 1，取每块第一次采到 1 的拍号。后者每次为 1 表示一拍结果入队。 |
| `out_valid`、`out_last`、`task_done` | 仅在 `out_valid=1` 时读取 `mask`、`data` 和 `out_last`。掩码第 j 位标明第 j 个 INT32 通道是否有效，从 0 起算。末拍交付时 `out_last=1`，下一拍 `task_done=1`。 |

ID 6 首块在第 36 拍更新最后一个 PE，第 37 拍采到 `arr_tile_done=1`，第 38 拍首行入队，第 39 拍交付。ID 7 在第 8 拍更新列累加器，第 9 拍采到完成标志，第 10 拍入队，第 11 拍交付。两条任务的末拍分别在第 176、20 拍，掩码均为 `0x1f`，只取前 5 个通道。地址和结果的对应关系见[架构分析](../../cmxm_architecture.md)。

## 复测条件

沿用[测试台](../../../tb/test_cmxm.py)的 NumPy 随机数生成器，先生成 A 再生成 B，取完整有符号 INT8 范围，保留 `prepare_task` 的默认随机填充。

- 排程对照用种子 `20261215`。外层 K 依次取 128、1、7、8、9、19、64、511，内层 N 取 8、13、64。每组生成 8×K 的 A 和 K×N 的 B，依次取 A 的前 1 至 8 行。每次先测整块，再连续提交逐行任务。A 从地址 0 分别打包，逐行时每行占 `8 × ⌈K/8⌉` 字节，所有行共享 B 基址 `0x40000`。
- 逐拍记录用种子 `20261214`，按[基准尺寸](../../../tb/test_cmxm_perf.py)顺序从 ID 0 执行到 7，A、B 基址为 `0`、`0x20000`。前六条的随机数消耗也会影响 ID 6、7 的数据。
