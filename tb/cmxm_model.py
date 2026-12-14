import math
from dataclasses import dataclass
from typing import List, Tuple
import numpy as np

CMEM_SIZE = 512 * 1024  # 512 KB (ADDR_W = 19)
MODE_GEMM = 0
MODE_GEMV = 1


@dataclass
class TaskConfig:
    task_id: int
    mode: int
    m_dim: int
    n_dim: int
    k_dim: int
    a_base_addr: int
    b_base_addr: int
    a_tile_stride: int
    b_tile_stride: int

    def pack_128b(self) -> int:
        """按 V1 规格书第 3 节严格打包为 128-bit 整数"""
        assert 0 <= self.task_id < 16
        assert self.mode in (MODE_GEMM, MODE_GEMV)
        assert 1 <= self.n_dim <= 65535 and 1 <= self.k_dim <= 65535
        assert self.mode == MODE_GEMV or (1 <= self.m_dim <= 65535)
        assert self.a_base_addr % 8 == 0
        assert self.b_base_addr % 64 == 0

        val = (self.task_id & 0xF)
        val |= (self.mode & 0x1) << 4
        val |= (self.m_dim & 0xFFFF) << 8
        val |= (self.n_dim & 0xFFFF) << 24
        val |= (self.k_dim & 0xFFFF) << 40
        val |= (self.a_base_addr & 0x7FFFF) << 56
        val |= (self.b_base_addr & 0x7FFFF) << 75
        val |= (self.a_tile_stride & 0x1FFFF) << 94
        val |= (self.b_tile_stride & 0x1FFFF) << 111
        return val


@dataclass
class ExpectedBeat:
    """Scoreboard 单拍比对基准"""
    data_lanes: List[int]  # 8 个有符号 INT32
    lane_mask: int         # 8-bit 有效掩码
    last: int              # 1-bit 任务末拍标志
    task_id: int           # 4-bit 任务 ID


class CmemModel:
    """模拟 512 KB 本地片上存储，支持按 Tile Stride 写入及越界脏数据注入"""

    def __init__(self, fill_byte: int = 0x5A):
        # 默认用非零脏字节初始化整块内存，自动暴露任何越界读 Bug
        self.mem = bytearray([fill_byte] * CMEM_SIZE)

    def write_bytes(self, addr: int, data: bytes) -> None:
        end = addr + len(data)
        assert 0 <= addr and end <= CMEM_SIZE, f"CMEM write OOB: {addr:#x}..{end:#x}"
        self.mem[addr:end] = data

    def read_int(self, addr: int, nbytes: int) -> int:
        assert addr % nbytes == 0, f"CMEM unaligned read: addr={addr:#x}, width={nbytes}"
        end = addr + nbytes
        assert 0 <= addr and end <= CMEM_SIZE, f"CMEM read OOB: {addr:#x}..{end:#x}"
        return int.from_bytes(self.mem[addr:end], byteorder="little", signed=False)

    def load_a_gemm(
        self,
        A: np.ndarray,
        base_addr: int,
        a_tile_stride: int,
        dirty_pad: bool = True,
        rng: np.random.Generator = None,
    ) -> None:
        assert A.dtype == np.int8 and A.ndim == 2
        M, K = A.shape
        assert a_tile_stride >= K
        m_tiles = math.ceil(M / 8)
        m_pad = m_tiles * 8

        if dirty_pad:
            rng = rng or np.random.default_rng(42)
            A_p = rng.integers(-128, 128, size=(m_pad, K), dtype=np.int8)
        else:
            A_p = np.zeros((m_pad, K), dtype=np.int8)
        A_p[:M, :] = A

        # 按 M-Tile 写入，支持非紧凑 stride（Tile 间隙保留脏数据）
        tiles = A_p.reshape(m_tiles, 8, K).transpose(0, 2, 1)  # [m_tiles, K, 8]
        for mt in range(m_tiles):
            addr = base_addr + (mt * a_tile_stride * 8)
            self.write_bytes(addr, tiles[mt].tobytes())

    def load_a_gemv(
        self,
        A: np.ndarray,
        base_addr: int,
        dirty_pad: bool = True,
        rng: np.random.Generator = None,
    ) -> None:
        assert A.dtype == np.int8 and A.ndim == 2 and A.shape[0] == 1
        K = A.shape[1]
        k_pad = math.ceil(K / 8) * 8

        if dirty_pad:
            rng = rng or np.random.default_rng(42)
            A_p = rng.integers(-128, 128, size=(k_pad,), dtype=np.int8)
        else:
            A_p = np.zeros((k_pad,), dtype=np.int8)
        A_p[:K] = A[0]
        self.write_bytes(base_addr, A_p.tobytes())

    def load_b(
        self,
        B: np.ndarray,
        base_addr: int,
        b_tile_stride: int,
        dirty_pad: bool = True,
        rng: np.random.Generator = None,
    ) -> None:
        assert B.dtype == np.int8 and B.ndim == 2
        K, N = B.shape
        k_groups = math.ceil(K / 8)
        n_tiles = math.ceil(N / 8)
        assert b_tile_stride >= k_groups
        k_pad = k_groups * 8
        n_pad = n_tiles * 8

        if dirty_pad:
            rng = rng or np.random.default_rng(123)
            B_p = rng.integers(-128, 128, size=(k_pad, n_pad), dtype=np.int8)
        else:
            B_p = np.zeros((k_pad, n_pad), dtype=np.int8)
        B_p[:K, :N] = B

        # shape: [n_tiles, k_pad, 8]，每个 N-Tile 占 k_groups * 64 字节
        tiles = B_p.reshape(k_pad, n_tiles, 8).transpose(1, 0, 2)
        for nt in range(n_tiles):
            addr = base_addr + (nt * b_tile_stride * 64)
            self.write_bytes(addr, tiles[nt].tobytes())


def golden_expected_beats(
    A: np.ndarray, B: np.ndarray, cfg: TaskConfig
) -> List[ExpectedBeat]:
    """
    位精确 Golden Model：
    输入原始 int8 矩阵 A/B 与任务配置，输出按硬件排空顺序排列的逐拍期望值。
    """
    assert A.dtype == np.int8 and B.dtype == np.int8
    if cfg.mode == MODE_GEMV:
        A_eff = A[:1, :]
        m_eff = 1
    else:
        A_eff = A
        m_eff = cfg.m_dim

    # 使用 int64 精确累加后截断回有符号 int32（严格匹配硬件 32-bit 补码回绕）
    D_full = (A_eff.astype(np.int64) @ B.astype(np.int64)).astype(np.int32)

    m_tiles = math.ceil(m_eff / 8)
    n_tiles = math.ceil(cfg.n_dim / 8)
    beats: List[ExpectedBeat] = []

    for mt in range(m_tiles):
        valid_rows = min(8, m_eff - 8 * mt)
        for nt in range(n_tiles):
            valid_cols = min(8, cfg.n_dim - 8 * nt)
            lane_mask = (1 << valid_cols) - 1
            for r in range(valid_rows):
                lanes = [0] * 8
                for c in range(valid_cols):
                    lanes[c] = int(D_full[8 * mt + r, 8 * nt + c])
                beats.append(
                    ExpectedBeat(
                        data_lanes=lanes,
                        lane_mask=lane_mask,
                        last=0,
                        task_id=cfg.task_id,
                    )
                )

    assert len(beats) == m_eff * n_tiles
    beats[-1].last = 1
    return beats