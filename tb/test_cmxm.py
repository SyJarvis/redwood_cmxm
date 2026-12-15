import math
import random
from collections import deque
from typing import Deque, List, Tuple

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge
import numpy as np

from cmxm_model import (
    CmemModel,
    ExpectedBeat,
    MODE_GEMM,
    MODE_GEMV,
    TaskConfig,
    golden_expected_beats,
)


def unpack_256b_signed_int32(raw_int: int) -> List[int]:
    """将 256-bit 整数解包为 8 个有符号 INT32"""
    lanes = []
    for j in range(8):
        u32 = (raw_int >> (32 * j)) & 0xFFFFFFFF
        s32 = u32 - 0x100000000 if (u32 & 0x80000000) else u32
        lanes.append(s32)
    return lanes


class CmxmTestbench:
    def __init__(self, dut, seed: int = 2026):
        self.dut = dut
        self.py_rng = random.Random(seed)
        self.np_rng = np.random.default_rng(seed)
        self.cmem = CmemModel(fill_byte=0x5A)

        # 反压配置（概率为 1.0 表示永远就绪，0.2 表示 80% 概率拉低反压）
        self.a_gnt_prob = 1.0
        self.b_gnt_prob = 1.0
        self.out_ready_prob = 1.0

        # Scoreboard 期望队列与统计
        self.expected_beats: Deque[ExpectedBeat] = deque()
        self.completed_task_ids: List[int] = []
        self.checked_beats = 0
        self.cycle_cnt = 0

    async def start(self) -> None:
        cocotb.start_soon(Clock(self.dut.clk, 4, "ns").start())  # 250 MHz

        # 初始化输入信号并复位
        self.dut.rst_n.value = 0
        self.dut.task_valid.value = 0
        self.dut.task_desc.value = 0
        self.dut.cmem_a_gnt.value = 0
        self.dut.cmem_a_rvalid.value = 0
        self.dut.cmem_a_rdata.value = 0
        self.dut.cmem_b_gnt.value = 0
        self.dut.cmem_b_rvalid.value = 0
        self.dut.cmem_b_rdata.value = 0
        self.dut.out_ready.value = 0

        for _ in range(5):
            await RisingEdge(self.dut.clk)

        # VP-06: 检查复位后关键输出归零
        assert int(self.dut.busy.value) == 0, "busy must be 0 after reset"
        assert int(self.dut.out_valid.value) == 0, "out_valid must be 0 after reset"
        assert int(self.dut.task_done.value) == 0, "task_done must be 0 after reset"
        assert int(self.dut.cmem_a_req.value) == 0, "cmem_a_req must be 0 after reset"
        assert int(self.dut.cmem_b_req.value) == 0, "cmem_b_req must be 0 after reset"

        self.dut.rst_n.value = 1
        self.dut.cmem_a_gnt.value = 1
        self.dut.cmem_b_gnt.value = 1
        self.dut.out_ready.value = 1
        await RisingEdge(self.dut.clk)

        # 启动后台并发验证组件
        cocotb.start_soon(self._cmem_port_a_responder())
        cocotb.start_soon(self._cmem_port_b_responder())
        cocotb.start_soon(self._output_monitor_and_checker())

    async def _cmem_port_a_responder(self) -> None:
        """Port A (64-bit, 8B 对齐) 1 拍固定延迟响应器 + 随机 gnt 反压"""
        while True:
            await RisingEdge(self.dut.clk)
            req = int(self.dut.cmem_a_req.value)
            gnt = int(self.dut.cmem_a_gnt.value)

            if req and gnt:
                addr = int(self.dut.cmem_a_addr.value)
                data = self.cmem.read_int(addr, nbytes=8)
                self.dut.cmem_a_rvalid.value = 1
                self.dut.cmem_a_rdata.value = data
            else:
                self.dut.cmem_a_rvalid.value = 0
                # 无效周期随机灌脏数据，验证硬件不会误采
                self.dut.cmem_a_rdata.value = self.py_rng.getrandbits(64)

            self.dut.cmem_a_gnt.value = 1 if (self.py_rng.random() < self.a_gnt_prob) else 0

    async def _cmem_port_b_responder(self) -> None:
        """Port B (512-bit, 64B 对齐) 1 拍固定延迟响应器 + 随机 gnt 反压"""
        while True:
            await RisingEdge(self.dut.clk)
            req = int(self.dut.cmem_b_req.value)
            gnt = int(self.dut.cmem_b_gnt.value)

            if req and gnt:
                addr = int(self.dut.cmem_b_addr.value)
                data = self.cmem.read_int(addr, nbytes=64)
                self.dut.cmem_b_rvalid.value = 1
                self.dut.cmem_b_rdata.value = data
            else:
                self.dut.cmem_b_rvalid.value = 0
                self.dut.cmem_b_rdata.value = self.py_rng.getrandbits(512)

            self.dut.cmem_b_gnt.value = 1 if (self.py_rng.random() < self.b_gnt_prob) else 0

    async def _output_monitor_and_checker(self) -> None:
        """Scoreboard 逐拍比对器 + Valid-Ready/task_done 协议断言"""
        stalled_payload = None
        expect_done_id = None

        while True:
            await RisingEdge(self.dut.clk)
            self.cycle_cnt += 1

            out_vld = int(self.dut.out_valid.value)
            out_rdy = int(self.dut.out_ready.value)
            out_data = int(self.dut.out_data.value)
            out_mask = int(self.dut.out_lane_mask.value)
            out_last = int(self.dut.out_last.value)
            out_tid = int(self.dut.out_task_id.value)
            t_done = int(self.dut.task_done.value)
            t_done_id = int(self.dut.task_done_id.value)

            # 1. VP-06: 检查 task_done 严格滞后 out_last 握手 1 拍
            if expect_done_id is not None:
                assert t_done == 1, f"[Cycle {self.cycle_cnt}] Expected task_done=1 for task {expect_done_id}"
                assert t_done_id == expect_done_id, (
                    f"[Cycle {self.cycle_cnt}] task_done_id mismatch: got {t_done_id}, exp {expect_done_id}"
                )
                self.completed_task_ids.append(t_done_id)
                expect_done_id = None
            else:
                assert t_done == 0, f"[Cycle {self.cycle_cnt}] Unexpected spurious task_done pulse"

            # 2. VP-06: 检查 Valid-Ready 稳定性（valid && !ready 时 payload 严禁跳变）
            cur_payload = (out_data, out_mask, out_last, out_tid)
            if stalled_payload is not None:
                assert out_vld == 1, f"[Cycle {self.cycle_cnt}] out_valid dropped while out_ready was 0"
                assert cur_payload == stalled_payload, (
                    f"[Cycle {self.cycle_cnt}] Output payload changed during stall!\n"
                    f"  prev={stalled_payload}\n  curr={cur_payload}"
                )

            # 3. 握手成功：逐拍比对 Scoreboard
            if out_vld and out_rdy:
                stalled_payload = None
                assert len(self.expected_beats) > 0, f"[Cycle {self.cycle_cnt}] Unexpected extra output beat!"
                exp = self.expected_beats.popleft()
                got_lanes = unpack_256b_signed_int32(out_data)

                assert out_tid == exp.task_id, (
                    f"[Beat {self.checked_beats}] task_id mismatch: got {out_tid}, exp {exp.task_id}"
                )
                assert out_mask == exp.lane_mask, (
                    f"[Beat {self.checked_beats}] lane_mask mismatch: got {out_mask:#04x}, exp {exp.lane_mask:#04x}"
                )
                assert out_last == exp.last, (
                    f"[Beat {self.checked_beats}] out_last mismatch: got {out_last}, exp {exp.last}"
                )
                assert got_lanes == exp.data_lanes, (
                    f"[Beat {self.checked_beats}] Data mismatch (task={exp.task_id}):\n"
                    f"  got={got_lanes}\n  exp={exp.data_lanes}"
                )

                # VP-03: 强检被屏蔽通道恒为 0
                for j in range(8):
                    if ((out_mask >> j) & 1) == 0:
                        assert got_lanes[j] == 0, f"Masked lane {j} is non-zero: {got_lanes[j]}"

                self.checked_beats += 1
                if out_last:
                    expect_done_id = out_tid
            elif out_vld and not out_rdy:
                stalled_payload = cur_payload
            else:
                stalled_payload = None

            # 驱动下一拍 out_ready（模拟 CVXM 反压）
            self.dut.out_ready.value = 1 if (self.py_rng.random() < self.out_ready_prob) else 0

    def prepare_task(
        self,
        task_id: int,
        mode: int,
        A: np.ndarray,
        B: np.ndarray,
        a_base: int = 0x00000,
        b_base: int = 0x20000,
        extra_a_stride: int = 0,
        extra_b_stride: int = 0,
        dirty_pad: bool = True,
    ) -> TaskConfig:
        """把矩阵加载进 CMEM、注册期望结果到 Scoreboard 并返回任务配置"""
        M, K = A.shape
        Kb, N = B.shape
        assert K == Kb

        k_groups = math.ceil(K / 8)
        a_stride = K + extra_a_stride
        b_stride = k_groups + extra_b_stride

        if mode == MODE_GEMV:
            self.cmem.load_a_gemv(A[:1, :], a_base, dirty_pad=dirty_pad, rng=self.np_rng)
        else:
            self.cmem.load_a_gemm(A, a_base, a_stride, dirty_pad=dirty_pad, rng=self.np_rng)
        self.cmem.load_b(B, b_base, b_stride, dirty_pad=dirty_pad, rng=self.np_rng)

        cfg = TaskConfig(
            task_id=task_id,
            mode=mode,
            m_dim=M,
            n_dim=N,
            k_dim=K,
            a_base_addr=a_base,
            b_base_addr=b_base,
            a_tile_stride=a_stride,
            b_tile_stride=b_stride,
        )
        self.expected_beats.extend(golden_expected_beats(A, B, cfg))
        return cfg

    async def push_tasks(self, cfgs: List[TaskConfig], timeout_cycles: int = 400000) -> None:
        """背靠背推送多条任务，每条描述符独立限制等待握手的周期数。"""
        for index, cfg in enumerate(cfgs):
            self.dut.task_valid.value = 1
            self.dut.task_desc.value = cfg.pack_128b()
            for _ in range(timeout_cycles):
                await RisingEdge(self.dut.clk)
                if int(self.dut.task_ready.value) == 1:
                    break
            else:
                self.dut.task_valid.value = 0
                raise TimeoutError(
                    f"Task handshake timeout after {timeout_cycles} cycles: "
                    f"index={index} task_id={cfg.task_id} task_ready={self.dut.task_ready.value} "
                    f"busy={self.dut.busy.value} out_valid={self.dut.out_valid.value} "
                    f"out_ready={self.dut.out_ready.value} checked_beats={self.checked_beats}"
                )
        self.dut.task_valid.value = 0

    async def wait_all_done(self, expected_task_ids: List[int], timeout_cycles: int = 200000) -> None:
        start_c = self.cycle_cnt
        while len(self.completed_task_ids) < len(expected_task_ids):
            await RisingEdge(self.dut.clk)
            if (self.cycle_cnt - start_c) > timeout_cycles:
                raise TimeoutError(
                    f"Simulation watchdog timeout! Remaining beats={len(self.expected_beats)}, "
                    f"completed_tasks={self.completed_task_ids}"
                )
        await RisingEdge(self.dut.clk)
        assert len(self.expected_beats) == 0, f"Unconsumed expected beats: {len(self.expected_beats)}"
        assert self.completed_task_ids == expected_task_ids, (
            f"Completed task_id order mismatch: got {self.completed_task_ids}, exp {expected_task_ids}"
        )
        assert int(self.dut.busy.value) == 0, "busy should deassert after all tasks complete"


# =============================================================================
# VP-01 ~ VP-06 测试用例集
# =============================================================================

@cocotb.test()
async def test_vp01_corner_shapes(dut):
    """VP-01: 边界尺寸遍历（M/N/K=1, 7, 8, 9, 17 跨块边界）"""
    tb = CmxmTestbench(dut, seed=101)
    await tb.start()

    shapes = [
        (MODE_GEMM, 1, 1, 1),
        (MODE_GEMV, 1, 1, 1),
        (MODE_GEMM, 7, 7, 7),
        (MODE_GEMM, 8, 8, 8),
        (MODE_GEMM, 9, 9, 9),
        (MODE_GEMM, 17, 13, 19),
        (MODE_GEMV, 1, 7, 7),
        (MODE_GEMV, 1, 8, 8),
        (MODE_GEMV, 1, 9, 9),
        (MODE_GEMV, 1, 25, 33),
    ]

    for idx, (mode, M, N, K) in enumerate(shapes):
        tid = idx % 16
        A = tb.np_rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        B = tb.np_rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        cfg = tb.prepare_task(tid, mode, A, B, dirty_pad=True)
        await tb.push_tasks([cfg])
        await tb.wait_all_done(tb.completed_task_ids + [tid])


@cocotb.test()
async def test_vp02_arithmetic_extremes(dut):
    """VP-02: 数值极值（全 -128、全 0、正负交替棋盘、长 K 累加）"""
    tb = CmxmTestbench(dut, seed=202)
    await tb.start()

    cases = [
        # (-128) * (-128) = +16384，重点抓符号扩展 Bug
        (MODE_GEMM, np.full((9, 17), -128, dtype=np.int8), np.full((17, 11), -128, dtype=np.int8)),
        (MODE_GEMV, np.full((1, 257), -128, dtype=np.int8), np.full((257, 13), -128, dtype=np.int8)),
        # 全 0 矩阵
        (MODE_GEMM, np.zeros((8, 16), dtype=np.int8), np.zeros((16, 8), dtype=np.int8)),
        # +127 与 -128 棋盘交替
        (
            MODE_GEMM,
            np.where((np.arange(10)[:, None] + np.arange(35)[None, :]) % 2 == 0, 127, -128).astype(np.int8),
            np.where((np.arange(35)[:, None] + np.arange(12)[None, :]) % 2 == 0, -128, 127).astype(np.int8),
        ),
        # 大 K 累加（注：INT8*INT8 最大积 16384，K<=65535 理论上界 1.07e9 恒不溢出 INT32）
        (MODE_GEMV, np.full((1, 513), 127, dtype=np.int8), np.full((513, 9), -128, dtype=np.int8)),
    ]

    for idx, (mode, A, B) in enumerate(cases):
        cfg = tb.prepare_task(idx, mode, A, B, dirty_pad=True)
        await tb.push_tasks([cfg])
        await tb.wait_all_done(tb.completed_task_ids + [idx])


@cocotb.test()
async def test_vp03_oob_dirty_data_masking(dut):
    """VP-03: 极端越界脏数据污染测试（K/N 填充区灌满 -128 / 0x7F）"""
    tb = CmxmTestbench(dut, seed=303)
    await tb.start()

    # 用全 0x80 (-128) 覆盖整块 CMEM，确保任何漏屏蔽的填充字节都会立刻造成巨大误差
    tb.cmem = CmemModel(fill_byte=0x80)
    for idx, (mode, M, N, K) in enumerate([
        (MODE_GEMV, 1, 1, 1),
        (MODE_GEMV, 1, 3, 9),
        (MODE_GEMM, 3, 5, 11),
    ]):
        A = np.ones((M, K), dtype=np.int8)
        B = np.ones((K, N), dtype=np.int8)
        cfg = tb.prepare_task(idx, mode, A, B, dirty_pad=True)
        await tb.push_tasks([cfg])
        await tb.wait_all_done(tb.completed_task_ids + [idx])


@cocotb.test()
async def test_vp04_random_backpressure_stress(dut):
    """VP-04: 三路独立随机反压压力测试（10% / 50% / 90% 停顿率）"""
    tb = CmxmTestbench(dut, seed=404)
    await tb.start()

    profiles = [
        (0.9, 0.9, 0.9),  # 轻度抖动（10% 停顿）
        (0.5, 0.5, 0.5),  # 中度抖动（50% 停顿）
        (0.15, 0.2, 0.1), # 重度极端反压（80~90% 停顿）
        (1.0, 0.1, 0.2),  # 非对称反压：A 快、B 极慢、输出极慢
        (0.1, 1.0, 0.2),  # 非对称反压：A 极慢、B 快、输出极慢
    ]

    tid = 0
    for a_p, b_p, out_p in profiles:
        tb.a_gnt_prob, tb.b_gnt_prob, tb.out_ready_prob = a_p, b_p, out_p
        for mode in (MODE_GEMM, MODE_GEMV):
            M = 1 if mode == MODE_GEMV else 11
            N, K = 13, 19
            A = tb.np_rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            B = tb.np_rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            cfg = tb.prepare_task(tid % 16, mode, A, B, dirty_pad=True)
            await tb.push_tasks([cfg])
            await tb.wait_all_done(tb.completed_task_ids + [tid % 16])
            tid += 1


@cocotb.test()
async def test_vp05_back_to_back_mixed_modes(dut):
    """VP-05: 满载背靠背混合切换（GEMM->GEMV->GEMV->GEMM）+ 随机非紧凑 Stride + 反压"""
    tb = CmxmTestbench(dut, seed=505)
    await tb.start()

    # 开启 50% 三路随机反压，叠加背靠背模式切换
    tb.a_gnt_prob, tb.b_gnt_prob, tb.out_ready_prob = 0.5, 0.5, 0.5

    sequence = [
        (0x1, MODE_GEMM, 10, 9, 11, 0x00000, 0x10000, 3, 2),
        (0x2, MODE_GEMV,  1, 17, 13, 0x04000, 0x18000, 0, 1),
        (0xA, MODE_GEMV,  1,  5,  7, 0x05000, 0x20000, 0, 0),
        (0xF, MODE_GEMM,  3, 15,  9, 0x06000, 0x24000, 5, 3),
        (0x4, MODE_GEMM, 16,  8, 16, 0x0A000, 0x2C000, 0, 0),
        (0x7, MODE_GEMV,  1, 24, 33, 0x0E000, 0x34000, 0, 2),
    ]

    cfgs = []
    exp_tids = []
    for tid, mode, M, N, K, a_base, b_base, ext_a, ext_b in sequence:
        A = tb.np_rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        B = tb.np_rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        cfgs.append(
            tb.prepare_task(
                task_id=tid,
                mode=mode,
                A=A,
                B=B,
                a_base=a_base,
                b_base=b_base,
                extra_a_stride=ext_a,
                extra_b_stride=ext_b,
                dirty_pad=True,
            )
        )
        exp_tids.append(tid)

    # 一次性连续压入 Task FIFO（触发全速背靠背切换）
    await tb.push_tasks(cfgs)
    await tb.wait_all_done(exp_tids)
