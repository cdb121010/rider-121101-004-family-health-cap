#!/bin/sh
set -eu
mkdir -p build

# 产品 RTL 源文件（双时钟域家庭保障联动引擎）
RTL="rtl/fg_reset_sync.v rtl/fg_afifo.v rtl/fg_sfifo.v rtl/fg_app_core.v rtl/fg_pay_agent.v rtl/fg_family_guard.v"

case "${1:-}" in
    replay)
        case_name=${2:-normal}
        case "$case_name" in normal|boundary) ;; *) exit 2 ;; esac
        iverilog -g2005 -s trace_tb -P "trace_tb.FILE=\"samples/$case_name.hex\"" -o build/trace.vvp fixture/trace_rom.v fixture/trace_tb.v
        vvp build/trace.vvp
        test -s build/input.vcd
        ;;
    sim)
        # 产品级自校验仿真：双时钟域、记分牌、逐拍硬不变量监控
        iverilog -g2005 -Wall -I rtl -o build/fg_sim.vvp $RTL tb/fg_family_guard_tb.v
        vvp build/fg_sim.vvp
        test -s build/fg_sim.vcd
        ;;
    synth-fixture)
        yosys -Q -p 'read_verilog fixture/trace_rom.v; hierarchy -check -top trace_rom; proc; select -assert-none t:$dlatch t:$adlatch; synth -top trace_rom; check -assert; write_json build/fixture.json' > build/fixture-synth.log
        test -s build/fixture.json
        ;;
    synth)
        # 默认综合产品顶层；也可显式传参：sh run.sh synth <top> <rtl...>
        if [ "$#" -ge 2 ]; then
            shift
            top=${1:?top module required}
            shift
            srcs="$*"
        else
            top=fg_family_guard
            srcs="$RTL"
        fi
        yosys -Q -p "read_verilog -I rtl $srcs; hierarchy -check -top $top; proc; select -assert-none t:\$dlatch t:\$adlatch; synth -top $top; check -assert; write_json build/netlist.json" > build/synth.log
        test -s build/netlist.json
        echo "synth OK: top=$top (no latches, no logic loops); see build/synth.log"
        ;;
    *) echo 'Usage: sh run.sh replay normal|boundary; sh run.sh sim; sh run.sh synth-fixture; sh run.sh synth [TOP RTL...]' >&2; exit 2 ;;
esac
