"""从指定的 Nangate45 典型角 Liberty 生成 127 个零延时 Verilog 功能模型。"""

import argparse
import hashlib
from importlib.metadata import PackageNotFoundError, version
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


LIB_SHA256 = "8d540a4d4cf6d09d27c87ad067857a9c0c2eeb023ab7a56e058cd3113db4e9b1"
MODEL_SHA256 = "95c538f5669a815377d0ffa560a5ddf6b715c23a2919e6a716476a3ee029e5b6"
HEADER = f"""// Functional translation of NangateOpenCellLibrary_typical.lib, SHA-256 {LIB_SHA256}.
// Copyright (C) 2004-2011, Nangate Inc. All rights reserved.
// Derived with pyosys 0.71 read_liberty and clock-gate statetable translation.
// Zero delay only. No setup, hold, recovery, removal, pulse-width or X timing checks.
// Only cells with logical outputs are emitted. Physical-only cells have no model.
`timescale 1ns/1ps"""

# Pyosys 出错时可能直接退出。在独立进程中仅使用固定文件名，用户路径不进入命令。
IMPORT_CELLS = """
from pyosys import libyosys as ys
ys.run_pass("read_liberty -ignore_miss_func cells.lib; opt_clean; check -assert; "
            "write_verilog -noattr imported.v", ys.Design())
"""


def groups(text, kind):
    parts = re.split(rf"^\s*{kind}\s*\((\w+)\)\s*\{{", text, flags=re.M)
    return dict(zip(parts[1::2], parts[2::2]))


def clock_gate(name, body):
    # 这八个门控单元仅有状态表。CK 低时锁存 E 或 E | SE，高时保持。
    inputs = re.search(r'statetable\s*\("([^"]+)","IQ"\)', body)[1].split()
    table = re.search(r'\btable\s*:\s*"([^"]+)"', body)[1]
    rows = "".join(table.replace("\\", "").split()).split(",")
    expected = {
        ("CK", "E"): ["LL:-:L", "LH:-:H", "H-:-:N"],
        ("CK", "E", "SE"): ["LLL:-:L", "LLH:-:H", "LHL:-:H", "LHH:-:H", "H--:-:N"],
    }
    if rows != expected.get(tuple(inputs)):
        raise ValueError(f"{name} 状态表与预期不符")
    function = re.search(r'state_function\s*:\s*"([^"]+)"', body)[1]
    return f"""module {name}({', '.join(inputs)}, GCK);
  input {', '.join(inputs)};
  output GCK;
  reg IQ;
  always @*
    if (!CK) IQ = {' | '.join(inputs[1:])};
  assign GCK = {function};
endmodule"""


def translate(liberty, verilog):
    modules = {m[1]: m[0] for m in re.finditer(r"^module (\w+)\(.*?endmodule", verilog, re.M | re.S)}
    output = [HEADER]
    for name, body in sorted(groups(liberty, "cell").items()):
        if not re.search(r"\bdirection\s*:\s*output\s*;", body):
            continue  # 无逻辑输出的填充、衬底接触和天线单元
        if name.startswith("CLKGATE"):
            output.append(clock_gate(name, body))
        elif name in modules:
            # 按原库顺序排列端口，兼容位置连接。
            pins = ", ".join(groups(body, "pin"))
            output.append(re.sub(r"^module \w+\(.*?\);", f"module {name}({pins});", modules[name]))
        else:
            raise ValueError(f"缺少功能模型 {name}")
    return ("\n\n".join(output) + "\n").encode()


def generate(source, target):
    if not source.is_file():
        raise ValueError(f"找不到 Liberty 文件 {source}")
    if target.exists() or target.is_symlink():
        raise ValueError(f"拒绝覆盖已有路径 {target}")
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != LIB_SHA256:
        raise ValueError(f"Liberty SHA-256 不匹配，需要 {LIB_SHA256}")
    if version("pyosys") != "0.71":
        raise ValueError("需要 pyosys==0.71")
    with tempfile.TemporaryDirectory(dir=target.parent) as directory:
        work = Path(directory)
        (work / "cells.lib").write_bytes(data)
        subprocess.run([sys.executable, "-c", IMPORT_CELLS], cwd=work, check=True)
        model = translate(data.decode(), (work / "imported.v").read_text())
        if hashlib.sha256(model).hexdigest() != MODEL_SHA256:
            raise ValueError("生成结果与已验证的 127 个单元模型不一致")
        pending = work / "model.v"
        pending.write_bytes(model)
        os.link(pending, target)  # 同一文件系统内发布，目标被并发创建时也不覆盖。
    print(f"{MODEL_SHA256}  {target}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("liberty", type=Path, help="NangateOpenCellLibrary_typical.lib")
    parser.add_argument("output", type=Path, help="要新建的 Verilog 文件")
    args = parser.parse_args()
    try:
        generate(args.liberty, args.output)
    except PackageNotFoundError:
        parser.error("需要 pyosys==0.71")
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))
