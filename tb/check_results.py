"""检查 cocotb 1.9 和 2.x 的 JUnit XML，防止用例漏跑或失败被掩盖。"""

import sys
import xml.etree.ElementTree as ET


TESTS = {
    "test_cmxm": {
        "test_vp01_corner_shapes",
        "test_vp02_arithmetic_extremes",
        "test_vp03_oob_dirty_data_masking",
        "test_vp04_random_backpressure_stress",
        "test_vp05_back_to_back_mixed_modes",
    },
    "test_cmxm_extra": {
        "test_b_request_timing",
        "test_vp01_all_edges",
        "test_vp02_max_k_dot",
        "test_reset_with_inflight_read",
        "test_reset_with_blocked_drain",
        "test_full_address_ranges",
        "test_vp06_queue_saturation",
    },
    "test_cmxm_perf": {"test_performance"},
}


def check(path, modules, testcase):
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError) as exc:
        sys.exit(f"{path} 无法读取仿真结果，{exc}")

    for node in root.iter():
        if node.tag in ("failure", "error", "skipped"):
            sys.exit(f"{path} 含 {node.tag}，请检查仿真日志")
        if any(node.get(key, "0") != "0" for key in ("failures", "errors", "skipped")):
            sys.exit(f"{path} 报告失败、错误或跳过")

    names = [case.get("name") for case in root.iter("testcase")]
    if not names or not all(names) or len(set(names)) != len(names):
        sys.exit(f"{path} 缺少测试结果、用例名为空或重复")
    expected = set(testcase.split(",")) if testcase else {
        name for module in modules.split(",") for name in TESTS[module]
    }
    if set(names) != expected:
        sys.exit(f"{path} 缺少 {sorted(expected - set(names))}，多出 {sorted(set(names) - expected)}")
    print(f"{path} tests={len(names)} passed={len(names)} failed=0 errors=0 skipped=0")


if __name__ == "__main__":
    check(*sys.argv[1:])
