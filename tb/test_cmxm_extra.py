"""CMXM 接口时序、尺寸上限、异步复位及逐地址回归。"""

from collections import deque
from itertools import product

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

from cmxm_model import CMEM_SIZE, CmemModel, ExpectedBeat, MODE_GEMM, MODE_GEMV, TaskConfig
from test_cmxm import CmxmTestbench, unpack_256b_signed_int32


@cocotb.test(timeout_time=2000, timeout_unit="ns")
async def test_b_request_timing(dut):
    """无反压时，K=32 的 4 个 B 请求应连续握手。"""
    tb = CmxmTestbench(dut, seed=604)
    await tb.start()
    a = np.ones((8, 32), dtype=np.int8)
    b = np.ones((32, 8), dtype=np.int8)
    cfg = tb.prepare_task(0, MODE_GEMM, a, b)
    await tb.push_tasks([cfg])

    # 任务握手为第 0 拍，第 1 拍从任务 FIFO 取出描述符。
    requests = []
    for cycle in range(1, 65):
        await RisingEdge(dut.clk)
        if int(dut.cmem_b_req.value) and int(dut.cmem_b_gnt.value):
            requests.append((cycle, int(dut.cmem_b_addr.value)))
    await tb.wait_all_done([0])
    dut._log.info("B handshakes (cycle after task accept, byte address)=%s", requests)
    assert requests == [(2 + i, cfg.b_base_addr + 64 * i) for i in range(4)]
    assert tb.checked_beats == 8


@cocotb.test(timeout_time=1000000, timeout_unit="ns")
async def test_vp01_all_edges(dut):
    """VP-01 面向 8 和 16 的分块边界，在随机反压下检查 147 个 GEMM 和 21 个 GEMV。"""
    tb = CmxmTestbench(dut, seed=605)
    await tb.start()
    tb.a_gnt_prob, tb.b_gnt_prob, tb.out_ready_prob = 0.41, 0.35, 0.5
    dims = (1, 7, 8, 9, 15, 16, 17)
    k_dims = (7, 8, 9)
    shapes = [(MODE_GEMM, m, n, k) for m, n, k in product(dims, dims, k_dims)]
    shapes += [(MODE_GEMV, 3, n, k) for n, k in product(dims, k_dims)]
    tb.py_rng.shuffle(shapes)

    # 每批 8 个独立存储区，等全部任务完成后才复用。task_id 允许重复。
    task_ids = []
    for start in range(0, len(shapes), 8):
        batch = []
        for i, (mode, m, n, k) in enumerate(shapes[start:start + 8]):
            a = tb.np_rng.integers(-128, 128, (m, k), dtype=np.int8)
            b = tb.np_rng.integers(-128, 128, (k, n), dtype=np.int8)
            tid = tb.py_rng.randrange(16)
            task_ids.append(tid)
            cfg = tb.prepare_task(
                tid, mode, a, b, a_base=0x1000 * i, b_base=0x70000 + 0x1000 * i,
                extra_a_stride=tb.py_rng.randrange(11), extra_b_stride=tb.py_rng.randrange(11),
            )
            batch.append(cfg)
        await tb.push_tasks(batch)
        await tb.wait_all_done(task_ids)

    assert len(task_ids) == 168
    assert tb.checked_beats == sum(
        (m if mode == MODE_GEMM else 1) * ((n + 7) // 8) for mode, m, n, _ in shapes
    )
    dut._log.info("Shape totals: tasks=%d beats=%d cycles=%d", len(task_ids), tb.checked_beats, tb.cycle_cnt)


@cocotb.test(timeout_time=1000000, timeout_unit="ns")
async def test_vp02_max_k_dot(dut):
    """VP-02 两种模式的最大 K、最大正积累加，以及最后一组 K 尾部屏蔽。"""
    tb = CmxmTestbench(dut, seed=606)
    await tb.start()
    # 两个只读操作数均为 -128，共享同一常量 CMEM。B 正好占用全部 512 KiB。
    tb.cmem = CmemModel(fill_byte=0x80)
    k = 65535
    expected = k * (-128) * (-128)
    tasks = []
    for tid, mode in enumerate((MODE_GEMM, MODE_GEMV)):
        tasks.append(TaskConfig(tid, mode, 8, 8, k, 0, 0, k, (k + 7) // 8))
        rows = 1 if mode == MODE_GEMV else 8
        for row in range(rows):
            tb.expected_beats.append(ExpectedBeat([expected] * 8, 0xFF, int(row == rows - 1), tid))
    await tb.push_tasks(tasks)
    await tb.wait_all_done([0, 1])
    assert tb.checked_beats == 9
    dut._log.info("Max K=%d GEMM/GEMV expected_lane=%d beats=%d", k, expected, tb.checked_beats)


# 复位用例单独驱动端口，复位时丢弃未返回的读请求。None 代表无效周期或填充字节。
_FOUR_STATE = "verilator" not in getattr(cocotb, "SIM_NAME", "").lower()
if _FOUR_STATE:
    try:
        from cocotb.binary import BinaryValue as _Bits
    except ImportError:
        from cocotb.types import LogicArray as _Bits


def _pack_bytes(lanes):
    if _FOUR_STATE:
        return _Bits("".join("X" * 8 if b is None else f"{b & 255:08b}" for b in reversed(lanes)))
    return sum(((0x5A if b is None else b) & 255) << (8 * i) for i, b in enumerate(lanes))


def _check_idle(dut):
    for key in ("out_valid", "busy", "task_done", "cmem_a_req", "cmem_b_req"):
        assert int(getattr(dut, key).value) == 0, key


async def _reset(dut, mid_cycle=False):
    if mid_cycle:
        await Timer(1, "ns")
    dut.rst_n.value = 0
    for key in ("task_valid", "task_desc", "cmem_a_gnt", "cmem_b_gnt",
                "cmem_a_rvalid", "cmem_b_rvalid", "out_ready"):
        getattr(dut, key).value = 0
    dut.cmem_a_rdata.value = _pack_bytes([None] * 8)
    dut.cmem_b_rdata.value = _pack_bytes([None] * 64)
    if mid_cycle:
        await Timer(500, "ps")
        _check_idle(dut)  # 在下一个时钟上升沿之前检查异步清零
    for _ in range(3):
        await RisingEdge(dut.clk)
    _check_idle(dut)
    dut.rst_n.value = 1
    dut.cmem_a_gnt.value = 1
    dut.cmem_b_gnt.value = 1
    await RisingEdge(dut.clk)
    _check_idle(dut)
    assert int(dut.task_ready.value) == 1


async def _interrupt_task(dut, drain):
    """输出阻塞，首任务执行，另两个任务排队。在读请求在途或结果排空时复位。"""
    sent = reads = stalls = 0
    for _ in range(160):
        dut.task_valid.value = int(sent < 3)
        if sent < 3:
            cfg = TaskConfig(sent + 1, MODE_GEMM, 8, 8, 64, 0, 0x20000, 64, 8)
            dut.task_desc.value = cfg.pack_128b()
        await RisingEdge(dut.clk)
        sent += int(dut.task_valid.value) & int(dut.task_ready.value)
        assert int(dut.task_done.value) == 0
        a = int(dut.cmem_a_req.value)
        b = int(dut.cmem_b_req.value)
        reads += a
        dut.cmem_a_rvalid.value = a
        dut.cmem_b_rvalid.value = b
        dut.cmem_a_rdata.value = _pack_bytes([7 if a else None] * 8)
        dut.cmem_b_rdata.value = _pack_bytes([5 if b else None] * 64)
        if int(dut.out_valid.value):
            stalls += 1
            assert int(dut.out_task_id.value) == 1 and int(dut.out_last.value) == 0
            assert int(dut.out_lane_mask.value) == 0xFF
            assert unpack_256b_signed_int32(int(dut.out_data.value)) == [64 * 7 * 5] * 8
        else:
            assert stalls == 0, "out_valid dropped during stall"
        if (drain and stalls == 8) or (not drain and reads == 7):
            assert sent == 3 and int(dut.task_ready.value) == 0 and int(dut.busy.value) == 1
            if drain:
                assert reads == 64
            else:
                assert stalls == 0 and a == 1
            dut._log.info("Before reset: submitted=%d A_reads=%d output_stalls=%d", sent, reads, stalls)
            await _reset(dut, mid_cycle=True)
            return
    raise AssertionError(f"Reset target not reached: sent={sent} reads={reads} stalls={stalls}")


async def _recover(dut, mode):
    """K=9、N=5 产生无效字节。GEMV 忽略 M=3。末拍持续反压 64 拍。"""
    rows = 1 if mode == MODE_GEMV else 3
    cfg = TaskConfig(14, mode, 3, 5, 9, 0, 0x20000, 9, 2)
    dut.task_desc.value = cfg.pack_128b()
    dut.task_valid.value = 1
    dut.out_ready.value = int(rows > 1)
    await RisingEdge(dut.clk)
    assert int(dut.task_ready.value) == 1
    dut.task_valid.value = 0

    a_reads = b_reads = seen = held = a_x = b_x = 0
    for _ in range(200):
        await RisingEdge(dut.clk)
        if seen == rows:
            assert int(dut.task_done.value) == 1 and int(dut.task_done_id.value) == cfg.task_id
            assert int(dut.out_valid.value) == 0 and int(dut.busy.value) == 0
            break
        assert int(dut.task_done.value) == 0 and int(dut.busy.value) == 1
        if int(dut.cmem_a_rvalid.value):
            a_x += int("X" in str(dut.cmem_a_rdata.value).upper())
        if int(dut.cmem_b_rvalid.value):
            b_x += int("X" in str(dut.cmem_b_rdata.value).upper())

        # 两端口始终授权，握手后的下一周期返回数据。
        a = int(dut.cmem_a_req.value)
        b = int(dut.cmem_b_req.value)
        dut.cmem_a_rvalid.value = a
        dut.cmem_b_rvalid.value = b
        if a:
            assert int(dut.cmem_a_addr.value) == cfg.a_base_addr + 8 * a_reads
        if b:
            assert int(dut.cmem_b_addr.value) == cfg.b_base_addr + 64 * b_reads
        a_valid = min(8, cfg.k_dim - 8 * a_reads) if mode == MODE_GEMV else rows
        dut.cmem_a_rdata.value = _pack_bytes([-2 if a and i < a_valid else None for i in range(8)])
        dut.cmem_b_rdata.value = _pack_bytes([
            3 if b and 8 * b_reads + i // 8 < cfg.k_dim and i % 8 < cfg.n_dim else None for i in range(64)
        ])
        a_reads += a
        b_reads += b

        if not int(dut.out_valid.value):
            assert held == 0, "out_valid dropped during last-beat stall"
            continue
        last = seen == rows - 1
        assert int(dut.out_task_id.value) == cfg.task_id and int(dut.out_last.value) == int(last)
        assert int(dut.out_lane_mask.value) == 0x1F
        assert unpack_256b_signed_int32(int(dut.out_data.value)) == [-54] * 5 + [0] * 3
        if int(dut.out_ready.value):
            seen += 1
            if seen == rows - 1:
                dut.out_ready.value = 0
        else:
            assert last
            held += 1
            if held == 64:
                dut.out_ready.value = 1
    else:
        raise AssertionError(f"Recovery timeout: seen={seen} held={held}")
    assert (a_reads, b_reads, seen, held) == (2 if mode == MODE_GEMV else 9, 2, rows, 64)
    if _FOUR_STATE:
        assert (a_x, b_x) == (1 if mode == MODE_GEMV else 9, 2)
    for _ in range(24):
        await RisingEdge(dut.clk)
        _check_idle(dut)
    dut._log.info(
        "Recovery mode=%d rows=%d held=%d four_state=%s X_valid_words_A=%d B=%d expected_lane=-54",
        mode, seen, held, _FOUR_STATE, a_x, b_x,
    )


@cocotb.test(timeout_time=3000, timeout_unit="ns")
async def test_reset_with_inflight_read(dut):
    """第 7 次 A 读握手后异步复位，随后验证 GEMV 恢复。"""
    cocotb.start_soon(Clock(dut.clk, 4, "ns").start())
    await _reset(dut)
    await _interrupt_task(dut, drain=False)
    await _recover(dut, MODE_GEMV)


@cocotb.test(timeout_time=3000, timeout_unit="ns")
async def test_reset_with_blocked_drain(dut):
    """排空首拍阻塞 8 拍后异步复位，随后验证 GEMM 恢复。"""
    cocotb.start_soon(Clock(dut.clk, 4, "ns").start())
    await _reset(dut)
    await _interrupt_task(dut, drain=True)
    await _recover(dut, MODE_GEMM)


class _CheckedMemory(CmemModel):
    """根据分块顺序分别生成 A、B 的字节地址，逐次比对实际握手。"""

    def plan(self, cfg):
        k_groups = (cfg.k_dim + 7) // 8
        a_words = k_groups if cfg.mode == MODE_GEMV else cfg.k_dim
        m_tiles = 1 if cfg.mode == MODE_GEMV else (cfg.m_dim + 7) // 8
        n_tiles = (cfg.n_dim + 7) // 8
        self.pending = {8: deque(), 64: deque()}
        for mt in range(m_tiles):
            for nt in range(n_tiles):
                a = cfg.a_base_addr + mt * cfg.a_tile_stride * 8
                b = cfg.b_base_addr + nt * cfg.b_tile_stride * 64
                self.pending[8].extend(range(a, a + 8 * a_words, 8))
                self.pending[64].extend(range(b, b + 64 * k_groups, 64))
        self.counts = {width: len(q) for width, q in self.pending.items()}
        self.highest = {width: max(q) for width, q in self.pending.items()}
        for width, q in self.pending.items():
            assert min(q) >= 0 and self.highest[width] + width <= CMEM_SIZE

    def read_int(self, addr, nbytes):
        q = self.pending[nbytes]
        assert q, f"Unexpected {nbytes}-byte read at {addr:#x}"
        expected = q.popleft()
        assert addr == expected, f"{nbytes}-byte read at {addr:#x}, expected {expected:#x}"
        return super().read_int(addr, nbytes)


@cocotb.test(timeout_time=3500000, timeout_unit="ns")
async def test_full_address_ranges(dut):
    """覆盖 CMEM 末地址、大跨度、4095/4096 个 K 分组及最大 M、N。"""
    tb = CmxmTestbench(dut, seed=42017)
    mem = _CheckedMemory()
    tb.cmem = mem
    await tb.start()
    cases = [
        # M, N, K, mode, A/B 字节基址, A/B 额外步长（各自端口的字数）
        # 单 Tile 的两个步长字段均取 17 位最大值，不发生跨 Tile 寻址。
        (8, 8, 1, MODE_GEMM, 0x7FFF8, 0, 0x1FFFE, 0x1FFFE),
        (8, 8, 1, MODE_GEMM, 0, 0x7FFC0, 0x1FFFE, 0x1FFFE),
        # 连续执行 4095、4096 组，让 K 分组计数的低 12 位都翻转。
        (8, 8, 32760, MODE_GEMM, 0, 0x40000, 0, 0),
        (8, 8, 32768, MODE_GEMM, 0, 0x40000, 0, 0),
        (65535, 1, 1, MODE_GEMM, 0x70000, 64, 0, 0),
        (1, 65535, 1, MODE_GEMV, 0x7FFF8, 0, 0, 0),
        # 最大 M、N 之后切回小尺寸，检查高位从 1 回到 0。
        (9, 9, 1, MODE_GEMM, 0, 64, 65534, 8188),
        (9, 9, 1, MODE_GEMM, 0x78, 0, 32767, 8190),
    ]
    totals = {8: 0, 64: 0}
    for tid, (m, n, k, mode, ab, bb, sa, sb) in enumerate(cases):
        a = tb.np_rng.integers(-128, 128, (m, k), dtype=np.int8)
        b = tb.np_rng.integers(-128, 128, (k, n), dtype=np.int8)
        if k == 1 and n == 1:
            b[0, 0] = -127
        if mode == MODE_GEMV:
            a[0, 0] = -113
        cfg = tb.prepare_task(tid, mode, a, b, a_base=ab, b_base=bb, extra_a_stride=sa, extra_b_stride=sb)
        if n == 65535:
            # B 占满 CMEM，但每个 64 B 块仅首行有效。在末块第 7 行重写 A，不覆盖有效 B。
            assert k == 1 and ab == CMEM_SIZE - 8 and bb == 0
            mem.load_a_gemv(a, ab, dirty_pad=True, rng=tb.np_rng)
        mem.plan(cfg)
        before = tb.checked_beats
        await tb.push_tasks([cfg])
        await tb.wait_all_done(tb.completed_task_ids + [tid], timeout_cycles=400000)
        for width in (8, 64):
            assert not mem.pending[width], f"{len(mem.pending[width])} missing {width}-byte reads"
            totals[width] += mem.counts[width]
        beats = tb.checked_beats - before
        assert beats == m * ((n + 7) // 8)
        dut._log.info(
            "Address check M=%d N=%d K=%d beats=%d A_reads=%d B_reads=%d A_max=%#x B_max=%#x",
            m, n, k, beats, mem.counts[8], mem.counts[64], mem.highest[8], mem.highest[64],
        )
    assert tb.checked_beats == 73795
    assert totals == {8: 81922, 64: 24585}
    dut._log.info("Range totals: tasks=%d beats=%d A_reads=%d B_reads=%d",
                  len(cases), tb.checked_beats, totals[8], totals[64])


@cocotb.test(timeout_time=5000, timeout_unit="ns")
async def test_vp06_queue_saturation(dut):
    """VP-06 长反压时容纳 7 条单拍任务，解除后连续交付前 4 条，重复 ID 也须保序。"""
    tb = CmxmTestbench(dut, seed=606)
    tb.out_ready_prob = 0.0
    await tb.start()
    ids = [3, 2, 2, 1, 1, 4, 4, 4, 9]
    cfgs = []
    for i, tid in enumerate(ids):
        a = np.array([[i + 1]], dtype=np.int8)
        b = np.full((1, 8), -(i + 2), dtype=np.int8)
        cfgs.append(tb.prepare_task(tid, MODE_GEMV, a, b, a_base=8 * i, b_base=0x20000 + 64 * i))

    await RisingEdge(dut.clk)  # 输出监视器开始驱动反压
    sender = cocotb.start_soon(tb.push_tasks(cfgs, timeout_cycles=400))
    accepted = 0
    for _ in range(320):
        await RisingEdge(dut.clk)
        assert int(dut.out_ready.value) == 0 and int(dut.task_done.value) == 0
        assert int(dut.task_valid.value) == 1
        accepted += int(dut.task_ready.value)
    assert accepted == 7 and int(dut.out_valid.value) == 1
    assert int(dut.task_ready.value) == 0 and int(dut.task_desc.value) == cfgs[7].pack_128b()
    assert tb.checked_beats == 0

    await Timer(1, "ns")  # 错开监视器的上升沿采样，下一拍驱动 ready
    tb.out_ready_prob = 1.0
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    assert int(dut.out_ready.value) == 1 and int(dut.out_valid.value) == 1
    for tid in ids[:4]:
        await RisingEdge(dut.clk)
        assert int(dut.task_done.value) == 1 and int(dut.task_done_id.value) == tid
    await sender
    await tb.wait_all_done(ids, timeout_cycles=256)
    assert tb.checked_beats == len(ids)
    dut._log.info("Blocked for 320 cycles, accepted=%d, consecutive done=%s, checked=%d",
                  accepted, ids[:4], tb.checked_beats)
