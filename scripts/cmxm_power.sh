#!/bin/bash
# CELL_MODELS 指向与目标库匹配的零延时 Verilog 功能模型。仿真不反标 SDF。
set -eu
export LC_ALL=C

power_fail() { echo "CMXM power: $* ($PWD)" >&2; exit 1; }
for var in TARGET_DB NETLIST CELL_MODELS; do
    file=${!var:-}
    [[ -f $file && -s $file && -r $file ]] || power_fail "请指定可读、非空的 $var 文件"
    [[ $file == /* ]] || export "$var=$PWD/$file"
done
[[ ${PERIOD_PS:-} =~ ^[1-9][0-9]{0,9}$ ]] && (( PERIOD_PS <= 2147483646 && PERIOD_PS % 2 == 0 )) ||
    power_fail "PERIOD_PS 必须是 int 范围内的正偶数"
for cmd in vcs pt_shell; do
    command -v "$cmd" >/dev/null || power_fail "找不到 $cmd"
done

# 有些工具报错后仍以 0 退出，同时核对日志和报告。
errors='^[[:space:]]*(error|fatal)([^[:alnum:]_]|$)|CMXM_POWER_FAIL'
run_logged() {
    local log=$1 rc=0
    shift
    "$@" > "$log" 2>&1 || rc=$?
    # pt_shell 会回显包含 error 命令的 Tcl 源码，只排除与源码完全相同的行。
    if [[ $rc != 0 || ! -s $log ]] || grep -Ei "$errors" "$log" | grep -Fvx -f "$work/cmxm_power.tcl" >/dev/null; then
        tail -n 20 "$log" >&2
        power_fail "请检查 $log (rc=$rc)"
    fi
}

mkdir -p sim_build
work=$(mktemp -d "$PWD/sim_build/power.XXXXXXXX")
echo "CMXM_POWER_DIR=$work"
cp scripts/cmxm_{constraints,power}.tcl tb/cmxm_power_tb.sv "$work/"
cd "$work"
run_logged vcs.log vcs -full64 -sverilog -timescale=1ps/1ps -debug_access+all -top cmxm_power_tb \
    "$CELL_MODELS" "$NETLIST" cmxm_power_tb.sv -pvalue+cmxm_power_tb.PERIOD_PS="$PERIOD_PS" -o simv
[[ -x simv ]] || power_fail "未生成 simv"

for mode in idle gemm gemv; do
    mkdir "$work/$mode"
    cd "$work/$mode"
    run_logged sim.log ../simv "+CASE=$mode" +DUMP
    case $mode in
        idle) cycles=512; counts="tasks=0 beats=0 a_reads=0 b_reads=0 macs=0" ;;
        gemm) cycles=616; counts="tasks=4 beats=32 a_reads=512 b_reads=64 macs=32768" ;;
        gemv) cycles=708; counts="tasks=32 beats=32 a_reads=512 b_reads=512 macs=32768" ;;
    esac
    start=$((5 * PERIOD_PS))
    end=$((start + cycles * PERIOD_PS))
    pass="CMXM_POWER_PASS case=$mode period_ps=$PERIOD_PS start_ps=$start end_ps=$end cycles=$cycles $counts"
    [[ $(grep '^CMXM_POWER_PASS' sim.log) == "$pass" ]] || power_fail "仿真统计异常，请检查 sim.log"
    echo "$pass"
    [[ -s activity.vcd ]] || power_fail "未生成活动波形"
    # VCD 从第 5 个完整周期后的低电平开始，逐个核对时钟边沿。
    awk -v p="$PERIOD_PS" -v n="$cycles" '
        /^[[:space:]]*\$timescale/ { unit=$2$3; if (!unit) {getline; unit=$1$2}; sub(/\$end$/, "", unit) }
        clk == "" && /^[[:space:]]*\$var[[:space:]]/ && $5 == "clk" { clk=$4 }
        /^#[0-9]+$/ { t=substr($0,2)+0; if (!ticks++) start=t }
        $0 == "0" clk || $0 == "1" clk {
            if (t != (5 + edges/2)*p || $0 != (edges%2) clk) bad=1
            edges++
        }
        END { exit (unit != "1ps" || clk == "" || bad || edges != 2*n+1 || start != 5*p || t != (5+n)*p) }
    ' activity.vcd || power_fail "VCD 时标、时钟或采样窗口异常"

    run_logged pt.log pt_shell -f ../cmxm_power.tcl
    [[ $(grep -c '^CMXM_POWER_DONE$' pt.log) == 1 ]] || power_fail "功耗分析未完成，请检查 pt.log"
    for f in units.rpt clock.rpt annotation.rpt power.rpt power_hier.rpt; do
        [[ -s $f ]] && grep -q '[^[:space:]]' "$f" || power_fail "缺少有效输出 $f"
    done
    if grep -Ei "$errors" *.rpt; then power_fail "报告含错误"; fi

    # 同一映射网表的全量门级 VCD。Nets 的首列来自活动文件，末列是总数。
    # 按实际计数核对，避免仅靠四舍五入后的百分比放过漏标。
    awk '
        FILENAME == "annotation.rpt" && $1 == "Nets" && $2 ~ /^[0-9]/ {
            gsub(/,/, ""); nets++
            if ($2+0 <= 0 || $2+0 != $NF+0) bad=1
        }
        FILENAME == "pt.log" && /annotation_ratio[[:space:]]*=/ {
            sub(/.*annotation_ratio[[:space:]]*=[[:space:]]*/, "")
            if ($0+0 != 100) bad=1
        }
        FILENAME == "power.rpt" && $1 == "Total" && $2 == "Power" && $3 == "=" && $4+0 > 0 { print; total++ }
        END { exit (bad || !nets || total != 1) }
    ' annotation.rpt pt.log power.rpt || power_fail "活动标注不完整或总功耗无效"
done
