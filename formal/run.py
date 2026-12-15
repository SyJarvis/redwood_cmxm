"""用 Pyosys 分别证明各组断言，并检查目标状态确实可达。"""

from pathlib import Path
import subprocess
import sys
import tempfile


# 检查模块、见证时间步。四种 FIFO 分别按顶层的实际位宽和深度求解。
JOBS = [
    ("cmxm_control", 18),
    ("cmxm_tasks", 21),
    ("cmxm_fifos", 12, 128, 2),
    ("cmxm_fifos", 12, 64, 4),
    ("cmxm_fifos", 12, 512, 4),
    ("cmxm_fifos", 12, 269, 4),
]


def solve(top, params, command, *rtl):
    from pyosys import libyosys as ys

    design = ys.Design()
    ys.run_pass(f"read_slang --top {top} {params} {' '.join(rtl)} formal/{top}.sv", design)
    ys.run_pass(
        f"prep -top {top} -flatten; async2sync; chformal -lower; memory_map; opt -full; "
        "bmuxmap; pmuxtree; simplemap; opt -full; check -assert; select -assert-any t:$assert; stat",
        design,
    )
    ys.run_pass(command, design)


def main(rtl):
    base = Path("sim_build/formal")
    base.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(dir=base, prefix="run."))
    print(f"形式验证日志和见证波形保存在 {work}", flush=True)
    for top, depth, *fifo in JOBS:
        name = f"{top}_{fifo[0]}x{fifo[1]}" if fifo else top
        params = f"-G DW={fifo[0]} -G DEPTH={fifo[1]}" if fifo else ""
        vcd = work / f"{name}.vcd"
        timeout = 600 if fifo else 90
        proof = (
            "sat -verify -seq 2 -prove-asserts -set-assumes -timeout 90; "
            f"sat -verify -tempinduct -seq 1 -maxsteps 4 -prove-asserts -set-assumes -timeout {timeout}"
        )
        cover = (
            f"sat -seq {depth} -set-assumes -set-at {depth} witness 1 "
            f"-show-ports -dump_vcd {vcd} -timeout 90"
        )
        for mode, command, *markers in (
            ("proof", proof, "SAT proof finished - no model found: SUCCESS!", "Induction step proven: SUCCESS!"),
            ("cover", cover, "SAT solving finished - model found:"),
        ):
            # Pyosys 遇到错误可能直接退出进程。每次独立求解并核对结束标记。
            log = work / f"{name}.{mode}.log"
            with log.open("w") as output:
                result = subprocess.run(
                    [sys.executable, __file__, "--solve", top, params, command, *rtl],
                    stdout=output, stderr=subprocess.STDOUT,
                )
            text = log.read_text()
            if result.returncode or not all(marker in text for marker in markers):
                sys.exit(f"{name} {mode} 未通过，请检查 {log}")
        if not vcd.is_file() or not vcd.stat().st_size:
            sys.exit(f"缺少有效见证波形 {vcd}")
        print(f"{name} 归纳证明通过，第 {depth} 步 witness 可达", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--solve"]:
        solve(*sys.argv[2:])
    else:
        main(sys.argv[1:])
