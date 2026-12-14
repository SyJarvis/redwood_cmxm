
工业界轻量级验证平台的标准（分层验证架构：Golden Model + CMEM Responder + Driver/Monitor/Scoreboard + 协议检查）


## 1.概述与设计范围

CMXM（Core Matrix Multiply Engine） 是 Redwood 单个 Tile 内的核心张量计算引擎。V1 版本对齐 Redwood Nano 的核心算力配比（单 Tile 64 个 INT8 MAC），采用一套可复用的 $8 \times 8$ INT8 乘加阵列，同时支持 Systolic GEMM（Prefill 阶段）与 高利用率 GEMV（单 Batch Decode 阶段）。


```
redwood_cmxm/
├── Makefile
├── docs/
│   └── cmxm_spec.md
├── rtl/
│   ├── cmxm_pkg.sv
│   ├── cmxm_fifo.sv
│   ├── cmxm_pe.sv
│   ├── cmxm_array.sv
│   ├── cmxm_ctrl.sv
│   └── cmxm_top.sv
└── tb/
    ├── cmxm_model.py      # 位精确 Golden Model + 描述符打包 + 512KB CMEM 模型
    └── test_cmxm.py       # Driver / Monitor / Scoreboard + VP-01 ~ VP-06 用例
```

### 安装仿真器与 Python 验证依赖（Ubuntu / Debian 示例）：
```
sudo apt update && sudo apt install -y verilator gtkwave make g++
pip install cocotb numpy pytest
verilator --version   # 建议 5.008 以上版本，对 SystemVerilog 支持最完善
```
