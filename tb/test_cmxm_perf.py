"""CMXM 单任务接口性能基准。用 make benchmark 单独运行。"""

import csv
import os

import cocotb
import numpy as np
from cocotb.triggers import FallingEdge, RisingEdge

from cmxm_model import MODE_GEMM, MODE_GEMV
from test_cmxm import CmxmTestbench
from test_cmxm_extra import _CheckedMemory


SHAPES = [
    (MODE_GEMM, 1, 1, 1), (MODE_GEMV, 1, 1, 1),
    *((MODE_GEMM, 8, 8, k) for k in (8, 64, 512, 4096)),
    (MODE_GEMM, 15, 13, 19), (MODE_GEMV, 1, 13, 19),
    (MODE_GEMM, 17, 17, 9), (MODE_GEMV, 1, 17, 9),
    (MODE_GEMM, 16, 16, 16), (MODE_GEMM, 64, 64, 128),
    *((mode, 1, 64, k) for k in (8, 64, 512, 4096) for mode in (MODE_GEMM, MODE_GEMV)),
]
PRESSURE_SHAPES = {(MODE_GEMM, 64, 64, 128), (MODE_GEMV, 1, 64, 512)}
PORTS = {"A": "a_gnt_prob", "B": "b_gnt_prob", "out": "out_ready_prob"}


async def _measure(tb, cfg, pressure):
    dut = tb.dut
    m = 1 if cfg.mode == MODE_GEMV else cfg.m_dim
    n, k = cfg.n_dim, cfg.k_dim
    mt, nt, kg = (m + 7) // 8, (n + 7) // 8, (k + 7) // 8
    ideal_last = 2 + nt * (kg + 6 if cfg.mode == MODE_GEMV else mt * (k + 17) + m)
    tb.cmem.plan(cfg)
    done_ids = tb.completed_task_ids + [cfg.task_id]
    await tb.push_tasks([cfg])  # 返回时恰为描述符握手上升沿 t0
    assert not int(dut.busy.value)

    first_a = first_b = first_out = last_out = 0
    a_reads = b_reads = beats = peak_bytes = stalls = 0
    a_fire = b_fire = 0
    for cycle in range(1, 4 * ideal_last + 32):
        if pressure != "none":
            # 台架在上升沿为下一拍产生授权。在下降沿调概率，避免多驱动和调度竞争。
            await FallingEdge(dut.clk)
            setattr(tb, PORTS[pressure], float(cycle % 2 == 0))
        await RisingEdge(dut.clk)
        assert (int(dut.cmem_a_rvalid.value), int(dut.cmem_b_rvalid.value)) == (a_fire, b_fire)
        peak_bytes = max(peak_bytes, 8 * a_fire + 64 * b_fire)
        if int(dut.task_done.value):
            assert cycle == last_out + 1 and int(dut.task_done_id.value) == cfg.task_id
            break

        a_req, b_req, valid = int(dut.cmem_a_req.value), int(dut.cmem_b_req.value), int(dut.out_valid.value)
        a_gnt, b_gnt, ready = int(dut.cmem_a_gnt.value), int(dut.cmem_b_gnt.value), int(dut.out_ready.value)
        # 仅指定接口在偶数拍拉低。实际等待只计请求有效且未获授权的周期。
        assert (a_gnt, b_gnt, ready) == tuple(int(port != pressure or cycle % 2) for port in PORTS)
        stalls += (a_req and not a_gnt) or (b_req and not b_gnt) or (valid and not ready)
        a_fire, b_fire = a_req & a_gnt, b_req & b_gnt
        if a_fire:
            first_a = first_a or cycle
            a_reads += 1
        if b_fire:
            first_b = first_b or cycle
            b_reads += 1
        if valid and ready:
            first_out = first_out or cycle
            last_out = cycle
            beats += 1
            assert int(dut.out_last.value) == (beats == m * nt)
    else:
        raise TimeoutError(f"benchmark timeout: {cfg}, pressure={pressure}")

    if pressure != "none":
        setattr(tb, PORTS[pressure], 1.0)
        assert stalls > 0 and last_out >= ideal_last
    else:
        assert first_a == first_b == 2 and peak_bytes == 72
        assert first_out == (kg + 8 if cfg.mode == MODE_GEMV else k + 20)
        assert last_out == ideal_last, (cfg, last_out, ideal_last)
    await tb.wait_all_done(done_ids)
    assert not any(tb.cmem.pending.values())
    assert a_reads == mt * nt * (kg if cfg.mode == MODE_GEMV else k)
    assert b_reads == mt * nt * kg and beats == m * nt
    mac_per_cycle = m * n * k / last_out
    return dict(
        mode=cfg.mode, m=m, n=n, k=k, pressure=pressure,
        req_a1=first_a, req_b1=first_b, out1=first_out, outLast=last_out, done=cycle,
        a_reads=a_reads, b_reads=b_reads, beats=beats, stalls=stalls,
        read_Bpc=round((8 * a_reads + 64 * b_reads) / last_out, 4), peak_Bpc=peak_bytes,
        mac_per_cycle=round(mac_per_cycle, 4), util_pct=round(100 * mac_per_cycle / 64, 4),
    )


@cocotb.test(timeout_time=2000000, timeout_unit="ns")
async def test_performance(dut):
    """比较 20 组无反压尺寸和两种模式各 3 组独立端口反压。"""
    tb = CmxmTestbench(dut, seed=20261214)
    tb.cmem = _CheckedMemory()
    await tb.start()
    rows = []
    for shape in SHAPES:
        mode, m, n, k = shape
        a = tb.np_rng.integers(-128, 128, (m, k), dtype=np.int8)
        b = tb.np_rng.integers(-128, 128, (k, n), dtype=np.int8)
        profiles = ("none", *PORTS) if shape in PRESSURE_SHAPES else ("none",)
        for pressure in profiles:
            cfg = tb.prepare_task(len(rows) % 16, mode, a, b)
            row = await _measure(tb, cfg, pressure)
            dut._log.info("CMXM benchmark %s", row)
            rows.append(row)

    path = os.environ.get("CMXM_BENCH_CSV", "benchmark.csv")
    with open(path, "w", encoding="utf-8", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)
    dut._log.info("CMXM benchmark wrote %d samples to %s", len(rows), path)
